#+test
#+build darwin
package main

import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import lc "../../localconfig"
import lw "../../localweb"
import "../../webdispatch"
import "../../webhost"
import gql "../../../vendor/odin-graphql/graphql"

@(private = "file")
ROOT :: "/private/synthetic-config"

@(private = "file")
launch :: proc(name: string, operands: ..string) -> (grant: webhost.Launch_Grant) {
	grant.name = name
	grant.count = copy(grant.operands[:], operands)
	return
}

@(private = "file")
accepted :: proc(grants: ..webhost.Launch_Grant) -> bool {
	owner := Web_Owner{root = ROOT, profile = "default"}
	c := new(Web_Config)
	defer free(c)
	c.owner = &owner
	return web_config_grants(c, grants)
}

@(test)
web_config_grants_take_one_read_and_one_mutation_with_exact_operands :: proc(t: ^testing.T) {
	read := launch("configuration")
	storage := launch("updateWorkflowStorageConfiguration", "--storage", "/private/synthetic-storage")
	testing.expect(t, accepted(read, storage))
	testing.expect(t, accepted(launch("updateHTTPServerConfiguration")))
	testing.expect(t, !accepted(read, read))
	testing.expect(t, !accepted(storage, launch("updateAssistantConfiguration")))
	testing.expect(t, !accepted(launch("updateWorkflowStorageConfiguration")))
	testing.expect(t, !accepted(launch("configuration", "--storage", "/private/synthetic-storage")))
	testing.expect(t, !accepted(launch("providers")))
}

@(test)
web_config_domain_binds_each_field_to_its_own_authority :: proc(t: ^testing.T) {
	owner := Web_Owner{root = ROOT, profile = "default"}
	c := new(Web_Config)
	defer free(c)
	c.owner = &owner
	grants := []webhost.Launch_Grant{launch("configuration"), launch("switchProfileConfiguration")}
	testing.expect(t, web_config_grants(c, grants))
	domain, built := web_config_domain(c)
	testing.expect(t, built)
	testing.expect_value(t, len(domain.queries), 1)
	testing.expect_value(t, len(domain.mutations), 1)
	read, read_ok := domain.queries[0].authority.?
	write, write_ok := domain.mutations[0].authority.?
	testing.expect(t, read_ok && write_ok)
	testing.expect_value(t, read, lw.Graphql_Authority{field = "configuration", scope = .Read, write = false})
	testing.expect_value(t, write, lw.Graphql_Authority{field = "switchProfileConfiguration", scope = .Admin, write = true})
	testing.expect_value(t, domain.mutations[0].scope, lw.Graphql_Scope.Admin)
}

// Both families and their shared types mount in one schema without collisions.
@(test)
web_config_and_providers_mount_together :: proc(t: ^testing.T) {
	owner := Web_Owner{root = ROOT, profile = "default"}
	c, p, d := new(Web_Config), new(Web_Providers), new(webdispatch.Dispatcher)
	defer {
		free(c)
		free(p)
		free(d)
	}
	c.owner, p.owner = &owner, &owner
	testing.expect(t, web_config_grants(c, {launch("configuration"), launch("updateWorkflowInstanceConfiguration",
		"--instance", "i", "--workflow", "w", "--source-identity", "s")}))
	testing.expect(t, web_providers_grants(p, {launch("list"), launch("show"),
		launch("remove", "--expected-revision", "1")}))
	configuration, config_ok := web_config_domain(c)
	providers, providers_ok := web_providers_domain(p)
	testing.expect(t, config_ok && providers_ok)
	testing.expect_value(t, webdispatch.register(d, configuration), webdispatch.Register_Error.None)
	testing.expect_value(t, webdispatch.register(d, providers), webdispatch.Register_Error.None)
	testing.expect_value(t, webdispatch.mount(d), gql.Config_Error.None)
}

// Join a bounded path with an explicit C terminator. The string borrows buf.
@(private = "file")
web_fixture_path :: proc(t: ^testing.T, buf: []u8, base, suffix: string) -> (string, bool) {
	limit := min(len(buf), min(posix.PATH_MAX, lc.MAX_PATH_BYTES + 1))
	if !testing.expect(t, len(suffix) < limit && len(base) <= limit - len(suffix) - 1,
		"web fixture path is too long") { return "", false }
	n := copy(buf, base)
	tail := copy(buf[n:], suffix)
	if !testing.expect(t, n == len(base) && tail == len(suffix), "incomplete web fixture path") { return "", false }
	n += tail
	buf[n] = 0
	return string(buf[:n]), true
}

// Create one private child. On success the caller owns cleanup and the root
// borrows its buffer until cleanup finishes.
@(private)
web_fixture_create :: proc(t: ^testing.T, buf: []u8, suffix: string, identity: ^Web_Identity) -> (string, bool) {
	parent := posix.getenv("TMPDIR")
	if parent == nil || len(parent) == 0 { parent = "/tmp" }
	if !testing.expect(t, string(parent)[0] == '/', "web fixture TMPDIR must be absolute") { return "", false }
	resolved: [posix.PATH_MAX]u8
	base_c := posix.realpath(parent, raw_data(resolved[:]))
	if !testing.expect(t, base_c != nil, "cannot resolve web fixture parent") { return "", false }
	base := string(base_c)
	info: posix.stat_t
	if !testing.expect(t, len(base) > 1 && posix.stat(base_c, &info) == .OK && posix.S_ISDIR(info.st_mode),
		"web fixture parent must be a directory below /") { return "", false }
	root, joined := web_fixture_path(t, buf, base, suffix)
	if !joined { return "", false }
	path := cstring(raw_data(buf))
	if !testing.expect(t, posix.mkdtemp(raw_data(buf)) != nil, "cannot create web fixture directory") { return "", false }
	transferred := false
	defer if !transferred {
		testing.expect(t, posix.rmdir(path) == .OK, "cannot roll back web fixture directory")
	}
	if !testing.expect(t, posix.lstat(path, &info) == .OK && posix.S_ISDIR(info.st_mode) &&
		info.st_uid == posix.geteuid() && transmute(u16)info.st_mode & 0o7777 == 0o700,
		"web fixture must be an owned 0700 directory") { return "", false }
	identity^ = {u64(u32(info.st_dev)), u64(info.st_ino)}
	transferred = true
	return root, true
}

@(private)
web_fixture_remove :: proc(t: ^testing.T, path: cstring, identity: Web_Identity, populated: bool) {
	info: posix.stat_t
	if !testing.expect(t, posix.lstat(path, &info) == .OK && posix.S_ISDIR(info.st_mode) &&
		u64(u32(info.st_dev)) == identity.device && u64(info.st_ino) == identity.inode,
		"web fixture directory identity changed") { return }
	if populated {
		testing.expect(t, os.remove_all(string(path)) == nil, "cannot remove web fixture tree")
	} else {
		testing.expect(t, posix.rmdir(path) == .OK, "cannot remove empty web fixture directory")
	}
}

// Initialize and adopt the default profile while the caller owns the root.
@(private)
web_fixture_adopt :: proc(t: ^testing.T, root: string) -> bool {
	loc, reason := lc.resolve(root, "default")
	if !testing.expect_value(t, reason, lc.Reason.None) { return false }
	_, reason = lc.init(&loc)
	if !testing.expect_value(t, reason, lc.Reason.None) { return false }
	txn: lc.Owner_Txn
	if !testing.expect_value(t, lc.owner_begin(root, &txn), lc.Owner_Outcome.Admit) { return false }
	defer lc.owner_end(&txn)
	return testing.expect_value(t, lc.owner_commit(&txn), lc.Owner_Outcome.Admit)
}

@(private = "file")
revision :: proc(t: ^testing.T, root: string) -> (i64, bool) {
	txn: lc.Owner_Txn
	if !testing.expect(t, lc.owner_begin(root, &txn) == .Admit, "cannot read the revision") { return 0, false }
	defer lc.owner_end(&txn)
	return txn.state.revision, true
}

@(private = "file")
public_config :: proc(root: string, grants: ..webhost.Launch_Grant) -> (config: webhost.Graphql_Config) {
	config.profile = "default"
	config.grants.public = true
	config.grants.config_count = copy(config.grants.config[:], grants)
	config.services.roots[.Config] = root
	return
}

// The liveness callback doubles as the failure trigger. Its last call of a
// request is the one made by settlement, immediately before publication.
@(private = "file")
Settle_Fault :: struct {
	backing:         mem.Allocator,
	calls, at:       int,
	dead, no_memory: bool,
	armed:           bool,
	refused:         int,
	fault:           lc.Owner_Fault,
}

@(private = "file")
settle_live :: proc(ctx: rawptr) -> bool {
	f := cast(^Settle_Fault)ctx
	f.calls += 1
	if f.calls != f.at { return true }
	f.armed = f.no_memory
	when lc.FAULTS {
		if f.fault != .None { lc.inject_owner_fault(f.fault) }
	}
	return !f.dead
}

@(private = "file")
settle_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Settle_Fault)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.armed {
			f.refused += 1
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// One request on the production answer path. The caller deletes the body.
@(private = "file")
answer :: proc(t: ^testing.T, w: ^Web_Public, config: ^webhost.Graphql_Config, fault: ^Settle_Fault, document: string) -> (body: string, answered, prepared: bool) {
	attempt: lw.Graphql_Attempt
	_ = lw.graphql_head(&attempt, true, 0, 8)
	_ = lw.graphql_dispatch(&attempt, true, true)
	escaped := document
	needs_escape := strings.contains(document, `"`)
	if needs_escape {
		replaced: bool
		escaped, replaced = strings.replace_all(document, `"`, `\"`, context.allocator)
		if !testing.expect(t, replaced, "cannot escape web fixture request") { return "", false, false }
	}
	defer if needs_escape { delete(escaped) }
	text, err := strings.concatenate({`{"query":"`, escaped, `"}`}, context.allocator)
	if !testing.expect(t, err == nil, "cannot encode web fixture request") { return "", false, false }
	defer delete(text)
	request := webhost.Graphql_Request {
		body = transmute([]u8)text, port = 4100, profile = config.profile, attempt = &attempt, ctx = w,
		services = &config.services, grants = config.grants, live = settle_live, live_ctx = fault,
	}
	reply, ok := web_public_answer(&request, {settle_alloc, fault})
	return string(reply), ok, true
}

// An appearance write at the current revision. The caller deletes the result.
@(private = "file")
appearance_write :: proc(t: ^testing.T, root: string) -> (string, bool) {
	current, read := revision(t, root)
	if !read { return "", false }
	digits: [32]u8
	number := strconv.write_int(digits[:], current, 10)
	document, err := strings.concatenate({`mutation { updateAppearanceConfiguration(input: {expectedRevision: `, number,
		`, expectedProfile: "default", colorScheme: "dark"}) { revision } }`}, context.allocator)
	if !testing.expect(t, err == nil, "cannot encode appearance write") { return "", false }
	return document, true
}

@(test)
web_config_settlement_without_a_replacement_leaves_no_reply :: proc(t: ^testing.T) {
	Case :: struct {
		dead:  bool,
		fault: lc.Owner_Fault,
		code:  string,
		moved: i64, // revisions published by the refused commit
	}
	cases := make([dynamic]Case, context.temp_allocator)
	append(&cases, Case{dead = true, code = "CONFIGURATION_UNAVAILABLE"})
	// Only builds with fault injection can fail or lose a commit.
	when lc.FAULTS {
		append(&cases, Case{fault = .Before_Rename, code = "CONFIGURATION_IO_FAILURE"})
		append(&cases, Case{fault = .After_Rename, code = `"reason":"Indeterminate"`, moved = 1})
	}
	buf: [posix.PATH_MAX]u8
	identity: Web_Identity
	root, created := web_fixture_create(t, buf[:], "/web-public-XXXXXX", &identity)
	if !created { return }
	defer web_fixture_remove(t, cstring(&buf[0]), identity, populated = true)
	if !web_fixture_adopt(t, root) { return }
	config := public_config(root, launch("updateAppearanceConfiguration"))
	w, opened := web_public_open_with(&config, {}, context.allocator)
	if !testing.expect(t, opened, "cannot open the public context") { return }
	defer web_public_close(w, context.allocator)

	// Count the liveness calls of a successful write.
	control := Settle_Fault{backing = context.allocator}
	{
		document, wrote := appearance_write(t, root)
		if !wrote { return }
		defer delete(document)
		body, ok, prepared := answer(t, w, &config, &control, document)
		if !prepared { return }
		defer delete(body)
		if !testing.expectf(t, ok && strings.has_prefix(body, `{"data":{`), "control %s", body) { return }
	}

	for c in cases {
		for no_memory in ([]bool{false, true}) {
			before, read := revision(t, root)
			if !read { return }
			fault := Settle_Fault{backing = context.allocator, at = control.calls, dead = c.dead, fault = c.fault, no_memory = no_memory}
			document, wrote := appearance_write(t, root)
			if !wrote { return }
			defer delete(document)
			reply, answered, prepared := answer(t, w, &config, &fault, document)
			if !prepared { return }
			defer delete(reply)
			if no_memory {
				testing.expectf(t, !answered && reply == "" && fault.refused > 0, "%s escaped as %v %s", c.code, answered, reply)
			} else {
				testing.expectf(t, answered && strings.contains(reply, c.code), "wanted %s got %s", c.code, reply)
			}
			after, read_after := revision(t, root)
			if !read_after { return }
			testing.expect_value(t, after, before + c.moved)
		}
	}
}

@(private = "file", thread_local)
held_outcome: lc.Owner_Outcome

@(private = "file")
refusing_begin :: proc(root: string, txn: ^lc.Owner_Txn, allocator: mem.Allocator) -> lc.Owner_Outcome {
	return held_outcome
}

@(test)
web_config_owner_outcomes_keep_their_wire_codes :: proc(t: ^testing.T) {
	Case :: struct {
		held: lc.Owner_Outcome,
		code: string,
	}
	cases := []Case {
		{.Unavailable, "CONFIGURATION_UNAVAILABLE"},
		{.Conflict, "CONFIGURATION_CONFLICT"},
		{.Denied, "FORBIDDEN"},
		{.Invalid, "INVALID_CONFIGURATION"},
		{.Io, "CONFIGURATION_IO_FAILURE"},
	}
	buf: [posix.PATH_MAX]u8
	identity: Web_Identity
	root, created := web_fixture_create(t, buf[:], "/web-public-XXXXXX", &identity)
	if !created { return }
	defer web_fixture_remove(t, cstring(&buf[0]), identity, populated = true)
	if !web_fixture_adopt(t, root) { return }
	config := public_config(root, launch("configuration"), launch("updateAppearanceConfiguration"))
	w, opened := web_public_open_with(&config, {}, context.allocator)
	if !testing.expect(t, opened, "cannot open the public context") { return }
	defer web_public_close(w, context.allocator)
	w.owner.begin = refusing_begin
	for c in cases {
		held_outcome = c.held
		write, wrote := appearance_write(t, root)
		if !wrote { return }
		defer delete(write)
		for document in ([]string{`{ configuration { revision } }`, write}) {
			fault := Settle_Fault{backing = context.allocator}
			reply, answered, prepared := answer(t, w, &config, &fault, document)
			if !prepared { return }
			testing.expectf(t, answered && strings.contains(reply, c.code), "%v gave %s", c.held, reply)
			delete(reply)
		}
	}
}

@(private = "file")
failing_stamp :: proc(at: time.Time, arena: mem.Allocator) -> (string, bool) {
	_, _ = make([]u8, 64, arena) // the arena is in use when the setup fails
	return "", false
}

@(test)
web_config_failed_request_setup_releases_its_arena :: proc(t: ^testing.T) {
	owner: Web_Owner
	testing.expect(t, !web_owner_begin_request(&owner, 4100, context.allocator, failing_stamp))
	// The arena maps its own memory, so the tracking allocator cannot see a leak.
	testing.expect(t, owner.memory.curr_block == nil)
	testing.expect_value(t, owner.memory.total_reserved, uint(0))
	testing.expect(t, owner.allocator.procedure == nil && owner.observed == "" && !owner.sampled)

	testing.expect(t, web_owner_begin_request(&owner, 4100, context.allocator))
	testing.expect(t, len(owner.observed) > 0 && owner.memory.curr_block != nil)
	web_owner_end_request(&owner)
}

// Whether the context mounts under this configuration. A store needs the native
// instance entry, which opening never calls.
@(private = "file")
opens :: proc(config: ^webhost.Graphql_Config) -> bool {
	reads := Web_Public_Reads{instance = instance_execute_native, sessions = web_session_reads_native()}
	w, ok := web_public_open_with(config, reads, context.allocator)
	if ok { web_public_close(w, context.allocator) }
	return ok
}

// Whether the context mounts with one more service root. The catalog root is
// granted only together with its configuration directory.
@(private = "file")
opens_with :: proc(root: string, service: webhost.Graphql_Service, path: string) -> bool {
	config := public_config(root, launch("configuration"))
	config.services.roots[service] = path
	if service == .Catalog { config.catalog_config = path }
	return opens(&config)
}

// Whether the context mounts with a catalog root, a catalog configuration
// directory and an instance store, each of which may be empty.
@(private = "file")
opens_apart :: proc(root, catalog_root, catalog_config, store: string) -> bool {
	config := public_config(root, launch("configuration"))
	config.services.roots[.Catalog] = catalog_root
	config.catalog_config = catalog_config
	config.store.root = store
	return opens(&config)
}

@(test)
web_config_owner_root_stays_apart_from_every_service_root :: proc(t: ^testing.T) {
	root_buf, other_buf, alias_buf: [posix.PATH_MAX]u8
	root_id, other_id, alias_id: Web_Identity
	root, root_created := web_fixture_create(t, root_buf[:], "/web-public-XXXXXX", &root_id)
	if !root_created { return }
	root_c := cstring(&root_buf[0])
	defer web_fixture_remove(t, root_c, root_id, populated = true)
	if !web_fixture_adopt(t, root) { return }
	other, other_created := web_fixture_create(t, other_buf[:], "/web-public-XXXXXX", &other_id)
	if !other_created { return }
	defer web_fixture_remove(t, cstring(&other_buf[0]), other_id, populated = false)
	alias_dir, alias_created := web_fixture_create(t, alias_buf[:], "/web-public-XXXXXX", &alias_id)
	if !alias_created { return }
	defer web_fixture_remove(t, cstring(&alias_buf[0]), alias_id, populated = false)
	link_buf, inside_buf: [posix.PATH_MAX]u8
	alias, alias_joined := web_fixture_path(t, link_buf[:], alias_dir, "/alias")
	if !alias_joined { return }
	inside, inside_joined := web_fixture_path(t, inside_buf[:], root, "/inside")
	if !inside_joined { return }
	link := cstring(&link_buf[0])
	if !testing.expect(t, posix.symlink(root_c, link) == .OK, "cannot create web fixture alias") { return }
	defer testing.expect(t, posix.unlink(link) == .OK, "cannot unlink web fixture alias")
	parent := root[:strings.last_index_byte(root, '/')]

	for service in webhost.Graphql_Service {
		if service == .Config { continue }
		testing.expectf(t, opens_with(root, service, other), "%v refused a disjoint root", service)
		for path in ([]string{root, alias, inside, parent}) {
			testing.expectf(t, !opens_with(root, service, path), "%v accepted %s", service, path)
		}
	}

	testing.expect(t, opens_apart(root, other, other, ""), "refused a disjoint catalog pair")
	testing.expect(t, opens_apart(root, "", "", other), "refused a disjoint store")
	testing.expect(t, !opens_apart(root, "", other, ""), "accepted a catalog configuration without its root")
	testing.expect(t, !opens_apart(root, other, "", ""), "accepted a catalog root without its configuration")
	for path in ([]string{root, alias, inside, parent}) {
		testing.expectf(t, !opens_apart(root, other, path, ""), "accepted catalog configuration %s", path)
		testing.expectf(t, !opens_apart(root, "", "", path), "accepted store %s", path)
	}
}
