#+build darwin
package main

import "core:c"
import "core:crypto/sha2"
import "core:mem"
import "core:sys/posix"
import catalog "../../catalog"
import lg "../../launchgate"
import ph "../../planhost"
import runhost "../../runhost"

Catalog_Launch_Authority :: struct {
	identity: catalog.File_Identity,
	fingerprint: [32]u8,
}

// lifetime: these owners and callback inputs stay in Launch_Server until
// synchronous transport execution has returned and runhost has joined workers.
Catalog_Launch_Server :: struct {
	intent: runhost.Catalog_Launch_Intent,
	run: Catalog_Run_State,
	root_live: bool,
	config_path, store_path: [CATALOG_PATH_BUF]u8,
	authority: Catalog_Launch_Authority,
	database: catalog.File_Identity,
	principal, dispatch_principal: rawptr,
	read, source, launch: bool,
}

launch_catalog_rights :: proc(s: ^Catalog_Launch_Server, principal: rawptr) -> bool {
	return principal != nil && principal == s.principal && s.read && s.source && s.launch
}

launch_catalog_caller :: proc(s: ^Catalog_Launch_Server, principal: rawptr) -> catalog.Caller {
	if !launch_catalog_rights(s, principal) { return {} }
	return {principal = "local", read = s.read, source = s.source}
}

launch_catalog_file_private :: proc(st: posix.stat_t) -> bool {
	return st.st_uid == posix.geteuid() && transmute(u16)st.st_mode == 0o100600 && st.st_nlink == 1
}

launch_catalog_file_bound :: proc(parent, fd: i32, leaf: cstring) -> (catalog.File_Identity, bool) {
	a, b: posix.stat_t
	if posix.fstat(posix.FD(fd), &a) != .OK || posix.fstatat(posix.FD(parent), leaf, &b, {.SYMLINK_NOFOLLOW}) != .OK { return {}, false }
	if !launch_catalog_file_private(a) || !launch_catalog_file_private(b) ||
	   a.st_dev != b.st_dev || a.st_ino != b.st_ino { return {}, false }
	return {u64(a.st_dev), u64(a.st_ino)}, true
}

launch_catalog_authority :: proc(parent: i32) -> (Catalog_Launch_Authority, bool) {
	leaf :: "catalog.authority"
	fd := posix.openat(posix.FD(parent), leaf, {.NOFOLLOW, .NONBLOCK, .CLOEXEC}, {})
	if fd < 0 { return {}, false }
	value, ok := launch_catalog_read_authority(parent, i32(fd), leaf)
	closed := posix.close(fd) == .OK
	if !ok || !closed { return {}, false }
	return value, true
}

launch_catalog_read_authority :: proc(parent, fd: i32, leaf: cstring) -> (Catalog_Launch_Authority, bool) {
	before, ok := launch_catalog_file_bound(parent, fd, leaf)
	if !ok { return {}, false }
	buf: [catalog.AUTHORITY_MAX + 1]u8
	n := 0
	for n < len(buf) {
		size := posix.read(posix.FD(fd), raw_data(buf[n:]), c.size_t(len(buf)-n))
		if size == 0 { break }
		if size < 0 {
			if posix.errno() == .EINTR { continue }
			return {}, false
		}
		n += int(size)
	}
	after, still := launch_catalog_file_bound(parent, fd, leaf)
	if !still || before != after || n == 0 || n == len(buf) { return {}, false }
	hash: sha2.Context_256
	fingerprint: [32]u8
	sha2.init_256(&hash)
	sha2.update(&hash, buf[:n])
	sha2.final(&hash, fingerprint[:])
	return {after, fingerprint}, true
}

launch_catalog_directory_bound :: proc(fd: i32, frozen: ^[CATALOG_PATH_BUF]u8, device, inode: u64) -> bool {
	current: [CATALOG_PATH_BUF]u8
	path, ok := catalog_run_fd_path(fd, &current)
	if !ok || current != frozen^ { return false }
	held: posix.stat_t
	if posix.fstat(posix.FD(fd), &held) != .OK || !catalog_directory_allowed(held, true) ||
	   u64(held.st_dev) != device || u64(held.st_ino) != inode { return false }
	lookup := catalog_directory(path)
	if lookup < 0 { return false }
	found: posix.stat_t
	matched := posix.fstat(posix.FD(lookup), &found) == .OK && found.st_dev == held.st_dev && found.st_ino == held.st_ino
	closed := posix.close(posix.FD(lookup)) == .OK
	return matched && closed
}

launch_catalog_roots_bound :: proc(s: ^Catalog_Launch_Server) -> bool {
	r := s.run.root
	return s.root_live &&
		launch_catalog_directory_bound(r.config_fd, &s.config_path, r.config_device, r.config_inode) &&
		launch_catalog_directory_bound(r.store_fd, &s.store_path, r.device, r.inode) &&
		runhost.catalog_launch_store_bound(&s.intent) && catalog_run_roots_apart(r, s.intent.req.root)
}

launch_catalog_owner_bound :: proc(ctx: rawptr) -> bool {
	s := (^Catalog_Launch_Server)(ctx)
	o := &s.run.owner
	r := s.run.root
	if o.db == nil || o.quarantined || o.identity != s.database || o.root.authority != s.run.expected.authority ||
	   o.root.config_fd != r.config_fd || o.root.store_fd != r.store_fd || !launch_catalog_roots_bound(s) { return false }
	database, db_ok := launch_catalog_file_bound(r.store_fd, o.candidate_fd, "catalog.sqlite")
	authority, auth_ok := launch_catalog_authority(r.config_fd)
	return db_ok && auth_ok && database == s.database && authority == s.authority
}

launch_catalog_prepare :: proc(server: ^Launch_Server, options: Launch_Options) -> bool {
	s := &server.catalog
	s.principal = launch_principal(server)
	s.read, s.source, s.launch = options.read, options.source, options.catalog_mode
	caller := launch_catalog_caller(s, s.principal)
	if caller.principal == "" || !runhost.catalog_launch_prepare(&s.intent, options.req) { return false }
	root, ok := catalog_read_root()
	if !ok { return false }
	s.run.root, s.root_live = root, true
	_, config_ok := catalog_run_fd_path(root.config_fd, &s.config_path)
	_, store_ok := catalog_run_fd_path(root.store_fd, &s.store_path)
	if !config_ok || !store_ok || !launch_catalog_roots_bound(s) { return false }
	req := &s.intent.req
	s.run.expected = {authority = req.snapshot.authority, id = req.snapshot.id, sequence = req.snapshot.sequence}
	s.run.inputs = ph.input_view(&req.inputs)
	owner, err := catalog.open_retention_reader(root)
	if err != .None { return false }
	s.run.owner = owner
	owner = {}
	prepared := launch_catalog_preview(s, caller, context.allocator)
	closed := catalog_run_close_owner(&s.run)
	return prepared && closed
}

launch_catalog_preview :: proc(s: ^Catalog_Launch_Server, caller: catalog.Caller, a: mem.Allocator) -> bool {
	o := &s.run.owner
	key := s.run.expected
	if catalog_run_current_head(o, caller, key, a) != .Ok { return false }
	authority, ok := launch_catalog_authority(s.run.root.config_fd)
	if !ok { return false }
	s.authority, s.database = authority, o.identity
	if !launch_catalog_owner_bound(s) { return false }
	detail, err := catalog.detail_inputs(o, caller, key.id, key, true, s.run.inputs, a)
	if err != .None { return false }
	defer {
		mem.zero_slice(detail.bytes)
		catalog.release_detail(&detail)
	}
	if !detail.current || !detail.active { return false }
	sel := runhost.Catalog_Selected{
		coord = {authority = detail.authority, id = string(detail.id[:detail.id_len]), sequence = detail.sequence},
		source = detail.bytes, revision = detail.revision, instance = detail.instance,
	}
	return runhost.catalog_launch_admit(&s.intent, sel, a)
}

launch_catalog_begin :: proc(ctx: rawptr, out: ^runhost.Catalog_Selected) -> runhost.Catalog_Status {
	s := (^Catalog_Launch_Server)(ctx)
	caller := launch_catalog_caller(s, s.dispatch_principal)
	if caller.principal == "" { return .Unauthorized }
	catalog_run_count("begin")
	if !runhost.catalog_launch_unchanged(&s.intent) || !launch_catalog_roots_bound(s) { return .Conflict }
	req := &s.intent.req
	s.run.inputs = ph.input_view(&req.inputs)
	pair := catalog.Digest_Pair{revision = s.intent.revision, instance = s.intent.instance}
	return catalog_run_begin_as(&s.run, out, caller, pair, launch_catalog_owner_bound, ctx, context.allocator)
}

launch_catalog_measure :: proc(ctx: rawptr) -> lg.Catalog_Facts {
	s := (^Catalog_Launch_Server)(ctx)
	caller := launch_catalog_caller(s, s.dispatch_principal)
	recognized := s.dispatch_principal != nil && s.dispatch_principal == s.principal
	facts := lg.Catalog_Facts{read = recognized && s.read, source = recognized && s.source, launch = recognized && s.launch}
	if caller.principal == "" { return facts }
	facts.owner_pair = launch_catalog_owner_bound(s)
	if !facts.owner_pair { return facts }
	status := catalog_run_validate_held(&s.run, context.allocator)
	facts.current_key = status == .Ok || status == .Denied
	facts.active = status == .Ok
	sel := &s.run.selection
	facts.revision = sel.revision == s.intent.revision && launch_catalog_source_matches(sel.bytes, s.intent.revision)
	facts.instance = sel.instance == s.intent.instance
	facts.request = s.run.caller == caller
	return facts
}

launch_catalog_source_matches :: proc(source: []u8, expected: [32]u8) -> bool {
	if len(source) == 0 { return false }
	hash: sha2.Context_256
	got: [32]u8
	sha2.init_256(&hash)
	sha2.update(&hash, source)
	sha2.final(&hash, got[:])
	return got == expected
}

launch_catalog_revalidate :: proc(ctx: rawptr) -> runhost.Catalog_Status {
	s := (^Catalog_Launch_Server)(ctx)
	f := launch_catalog_measure(ctx)
	if !f.read || !f.source || !f.launch { return .Unauthorized }
	if !f.active || !f.current_key || !f.owner_pair || !f.revision || !f.instance || !f.request ||
	   !runhost.catalog_launch_unchanged(&s.intent) || catalog_run_probe(CATALOG_RUN_REVALIDATE_FAIL) { return .Conflict }
	return .Ok
}

launch_catalog_release :: proc(ctx: rawptr) -> bool {
	s := (^Catalog_Launch_Server)(ctx)
	return catalog_run_release(&s.run)
}

launch_catalog_close :: proc(s: ^Catalog_Launch_Server) -> bool {
	if !s.root_live { return !s.run.cleanup_failed }
	if s.run.opened { _ = catalog_run_release(&s.run) }
	if s.run.retained { _ = catalog_run_close_owner(&s.run) }
	if s.run.retained { return false }
	s.root_live = false
	if !catalog_close_root_checked(s.run.root) { s.run.cleanup_failed = true }
	return !s.run.cleanup_failed
}

launch_catalog_execute :: proc(server: ^Launch_Server, principal: rawptr) -> runhost.Launch_Report {
	s := &server.catalog
	if !launch_catalog_rights(s, principal) || !launch_live(server) { return {} }
	s.dispatch_principal = principal
	host := runhost.Catalog_Host{ctx = s, begin = launch_catalog_begin, revalidate = launch_catalog_revalidate, release = launch_catalog_release}
	report := runhost.catalog_launch_execute(&s.intent, &host, &server.gate, launch_live, server, launch_catalog_measure, s, context.allocator)
	s.dispatch_principal = nil
	if report.committed { catalog_run_count("commit") }
	if report.started { catalog_run_count("claim") }
	when CATALOG_RUN_DRIVER {
		for _ in 0 ..< report.dispatches { catalog_run_count("dispatch") }
		for _ in 0 ..< report.joined_results { catalog_run_count("joined_result") }
	}
	if !launch_catalog_close(s) { report.ok = false }
	return report
}
