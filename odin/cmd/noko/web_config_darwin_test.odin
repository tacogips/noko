#+test
#+build darwin
package main

import "core:mem"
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

// A private synthetic directory. Returns a slice of buf.
@(private = "file")
scratch :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8) -> string {
	parent := posix.realpath(".raven", raw_data(buf[:]))
	if parent == nil { testing.fail_now(t, "cannot resolve .raven") }
	n := len(string(parent))
	n += copy(buf[n:], "/web-public-XXXXXX")
	buf[n] = 0
	if posix.mkdtemp(raw_data(buf[:])) == nil { testing.fail_now(t, "cannot create directory") }
	return string(buf[:n])
}

// An initialized configuration root whose default profile is adopted.
@(private = "file")
adopted :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8) -> string {
	root := scratch(t, buf)
	loc, reason := lc.resolve(root, "default")
	testing.expect_value(t, reason, lc.Reason.None)
	_, reason = lc.init(&loc)
	testing.expect_value(t, reason, lc.Reason.None)
	txn: lc.Owner_Txn
	testing.expect_value(t, lc.owner_begin(root, &txn), lc.Owner_Outcome.Admit)
	testing.expect_value(t, lc.owner_commit(&txn), lc.Owner_Outcome.Admit)
	lc.owner_end(&txn)
	return root
}

@(private = "file")
revision :: proc(t: ^testing.T, root: string) -> i64 {
	txn: lc.Owner_Txn
	if lc.owner_begin(root, &txn) != .Admit { testing.fail_now(t, "cannot read the revision") }
	defer lc.owner_end(&txn)
	return txn.state.revision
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
answer :: proc(w: ^Web_Public, config: ^webhost.Graphql_Config, fault: ^Settle_Fault, document: string) -> (string, bool) {
	attempt: lw.Graphql_Attempt
	_ = lw.graphql_head(&attempt, true, 0, 8)
	_ = lw.graphql_dispatch(&attempt, true, true)
	escaped, _ := strings.replace_all(document, `"`, `\"`, context.temp_allocator)
	text := strings.concatenate({`{"query":"`, escaped, `"}`}, context.temp_allocator)
	request := webhost.Graphql_Request {
		body = transmute([]u8)text, port = 4100, profile = config.profile, attempt = &attempt, ctx = w,
		services = &config.services, grants = config.grants, live = settle_live, live_ctx = fault,
	}
	body, ok := web_public_answer(&request, {settle_alloc, fault})
	return string(body), ok
}

// An appearance write at the current revision, in temporary memory.
@(private = "file")
appearance_write :: proc(t: ^testing.T, root: string) -> string {
	digits: [32]u8
	number := strconv.write_int(digits[:], revision(t, root), 10)
	return strings.concatenate({`mutation { updateAppearanceConfiguration(input: {expectedRevision: `, number,
		`, expectedProfile: "default", colorScheme: "dark"}) { revision } }`}, context.temp_allocator)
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
	buf: [posix.PATH_MAX + 1]u8
	root := adopted(t, &buf)
	config := public_config(root, launch("updateAppearanceConfiguration"))
	w, opened := web_public_open_with(&config, {}, context.allocator)
	if !opened { testing.fail_now(t, "cannot open the public context") }
	defer web_public_close(w, context.allocator)

	// Count the liveness calls of a successful write.
	control := Settle_Fault{backing = context.allocator}
	body, ok := answer(w, &config, &control, appearance_write(t, root))
	testing.expectf(t, ok && strings.has_prefix(body, `{"data":{`), "control %s", body)
	delete(body)

	for c in cases {
		for no_memory in ([]bool{false, true}) {
			before := revision(t, root)
			fault := Settle_Fault{backing = context.allocator, at = control.calls, dead = c.dead, fault = c.fault, no_memory = no_memory}
			reply, answered := answer(w, &config, &fault, appearance_write(t, root))
			if no_memory {
				testing.expectf(t, !answered && reply == "" && fault.refused > 0, "%s escaped as %v %s", c.code, answered, reply)
			} else {
				testing.expectf(t, answered && strings.contains(reply, c.code), "wanted %s got %s", c.code, reply)
			}
			delete(reply)
			testing.expect_value(t, revision(t, root), before + c.moved)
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
	buf: [posix.PATH_MAX + 1]u8
	root := adopted(t, &buf)
	config := public_config(root, launch("configuration"), launch("updateAppearanceConfiguration"))
	w, opened := web_public_open_with(&config, {}, context.allocator)
	if !opened { testing.fail_now(t, "cannot open the public context") }
	defer web_public_close(w, context.allocator)
	w.owner.begin = refusing_begin
	for c in cases {
		held_outcome = c.held
		for document in ([]string{`{ configuration { revision } }`, appearance_write(t, root)}) {
			fault := Settle_Fault{backing = context.allocator}
			reply, answered := answer(w, &config, &fault, document)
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
	root_buf, other_buf, alias_buf: [posix.PATH_MAX + 1]u8
	root := adopted(t, &root_buf)
	other := scratch(t, &other_buf)
	alias_dir := scratch(t, &alias_buf)
	alias := strings.concatenate({alias_dir, "/alias"}, context.temp_allocator)
	inside := strings.concatenate({root, "/inside"}, context.temp_allocator)
	testing.expect(t, posix.symlink(strings.clone_to_cstring(root, context.temp_allocator), strings.clone_to_cstring(alias, context.temp_allocator)) == .OK)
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
