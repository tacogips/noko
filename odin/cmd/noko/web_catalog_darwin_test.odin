#+test
#+build darwin
package main

// The public workflow registry adapter, entered through web_public_open_with
// over private synthetic directories.

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import catalog "../../catalog"
import ins "../../instances"
import lc "../../localconfig"
import lw "../../localweb"
import ps "../../publicsessions"
import runhost "../../runhost"
import sd "../../sessiondirectory"
import sv "../../sessionview"
import "../../webhost"

@(private = "file")
LIST :: `{"query":"{ workflows { workflows { workflowId } errors { code } } }"}`

@(private = "file")
EMPTY :: `{"data":{"workflows":{"workflows":[],"errors":[]}}}`

@(private = "file")
DELETE :: `{"query":"mutation { deleteMutableWorkflow(input: {target: {workflowId: \"absent\"}}) { accepted errors { code } } }"}`

@(private = "file")
Fixture :: struct {
	path: [1024]u8,
	// The base directory and its private or open children.
	base, user, project, project_config, open: string,
}

@(private = "file")
child :: proc(t: ^testing.T, base, name: string, mode: posix.mode_t) -> string {
	path := strings.concatenate({base, "/", name}, context.temp_allocator)
	text := strings.clone_to_cstring(path, context.temp_allocator)
	testing.expect(t, posix.mkdir(text, mode) == .OK && posix.chmod(text, mode) == .OK, path)
	return path
}

@(private = "file")
open_fixture :: proc(t: ^testing.T, f: ^Fixture) -> bool {
	temporary := strings.clone_to_cstring(os.get_env("TMPDIR", context.temp_allocator), context.temp_allocator)
	resolved: [1024]u8
	if posix.realpath(temporary, raw_data(resolved[:])) == nil { return false }
	n := copy(f.path[:], string(cstring(raw_data(resolved[:]))))
	n += copy(f.path[n:], "/web-catalog.XXXXXX")
	if posix.mkdtemp(raw_data(f.path[:])) == nil { return false }
	f.base = string(f.path[:n])
	owner_only := posix.mode_t{.IRUSR, .IWUSR, .IXUSR}
	f.user = child(t, f.base, "user", owner_only)
	f.project = child(t, f.base, "project", owner_only)
	f.project_config = child(t, f.base, "project-config", owner_only)
	f.open = child(t, f.base, "open", owner_only + {.IRGRP, .IXGRP, .IROTH, .IXOTH})

	fd := i32(posix.open(strings.clone_to_cstring(f.user, context.temp_allocator), {}))
	defer _ = posix.close(posix.FD(fd))
	info: posix.stat_t
	if fd < 0 || posix.fstat(posix.FD(fd), &info) != .OK { return false }
	root := catalog.Verified_Root{store_fd = fd, config_fd = fd, device = u64(info.st_dev), inode = u64(info.st_ino), config_device = u64(info.st_dev), config_inode = u64(info.st_ino)}
	owner, err := catalog.open(root, .Init, context.allocator)
	return err == .None && catalog.close(&owner) == .None
}

@(private = "file")
config_of :: proc(f: ^Fixture, launch: webhost.Catalog_Launch) -> webhost.Graphql_Config {
	config := webhost.Graphql_Config{profile = "default", grants = {public = true, scope = .Read, catalog = launch}, catalog_config = f.user}
	config.services.roots[.Catalog] = f.user
	return config
}

@(private = "file")
always_live :: proc(ctx: rawptr) -> bool {
	return true
}

// The caller deletes the returned text.
@(private = "file")
ask :: proc(t: ^testing.T, w: ^Web_Public, config: ^webhost.Graphql_Config, body: string, loc := #caller_location) -> string {
	attempt: lw.Graphql_Attempt
	_ = lw.graphql_head(&attempt, true, 0, 8)
	_ = lw.graphql_dispatch(&attempt, true, true)
	request := webhost.Graphql_Request {
		body = transmute([]u8)body, port = 4100, profile = config.profile, attempt = &attempt, ctx = w,
		services = &config.services, grants = config.grants, live = always_live, catalog_config = config.catalog_config,
	}
	reply, ok := web_public_answer(&request, context.allocator)
	testing.expect(t, ok, loc = loc)
	return string(reply)
}

@(test)
web_catalog_refuses_unsafe_launches :: proc(t: ^testing.T) {
	f := new(Fixture)
	defer free(f)
	if !open_fixture(t, f) {
		testing.expect(t, false, "cannot create the private fixture")
		return
	}
	defer _ = os.remove_all(f.base)

	// The control shows that each refusal below comes from its one change.
	control := config_of(f, {registry = true, project = f.project, project_config = f.project_config})
	w, ok := web_public_open_with(&control, {}, context.allocator)
	if !testing.expect(t, ok) { return }
	web_public_close(w, context.allocator)

	duplicate := webhost.Catalog_Launch{registry = true, bundle_count = 2}
	duplicate.bundles[0], duplicate.bundles[1] = "first=/synthetic/a.json", "first=/synthetic/b.json"
	relative := webhost.Catalog_Launch{registry = true, bundle_count = 1}
	relative.bundles[0] = "first=relative.json"
	refused := [?]webhost.Catalog_Launch{
		{registry = true, project = f.user, project_config = f.project_config},
		{registry = true, project = f.open, project_config = f.project_config},
		{registry = true, project = f.project, project_config = f.open},
		{registry = true, local_root = f.user},
		{registry = true, local_root = f.open},
		{registry = true, consolidate_min = 3, consolidate_max = 2},
		duplicate,
		relative,
	}
	for launch, i in refused {
		config := config_of(f, launch)
		mounted, opened := web_public_open_with(&config, {}, context.allocator)
		testing.expectf(t, !opened && mounted == nil, "launch %d was mounted", i)
		if opened { web_public_close(mounted, context.allocator) }
	}

	// The registry never mounts without the pinned history catalog.
	unpaired := config_of(f, {registry = true})
	unpaired.catalog_config, unpaired.services.roots[.Catalog] = "", ""
	mounted, opened := web_public_open_with(&unpaired, {}, context.allocator)
	testing.expect(t, !opened && mounted == nil)
	if opened { web_public_close(mounted, context.allocator) }
}

@(test)
web_catalog_mounts_each_granted_root_only :: proc(t: ^testing.T) {
	f := new(Fixture)
	defer free(f)
	if !open_fixture(t, f) {
		testing.expect(t, false, "cannot create the private fixture")
		return
	}
	defer _ = os.remove_all(f.base)

	Case :: struct { launch: webhost.Catalog_Launch, lists, deletes: bool }
	for item, i in ([?]Case{
		{{registry = true}, true, false},
		{{registry = true, author = true}, true, false},
		{{registry = true, delete = true}, true, false},
		{{author = true, delete = true}, false, true},
	}) {
		config := config_of(f, item.launch)
		w, ok := web_public_open_with(&config, {}, context.allocator)
		if !testing.expect(t, ok) { continue }
		listed := ask(t, w, &config, LIST)
		testing.expectf(t, (listed == EMPTY) == item.lists, "case %d list: %s", i, listed)
		delete(listed)
		removed := ask(t, w, &config, DELETE)
		if item.deletes {
			testing.expectf(t, strings.contains(removed, `"accepted":false`) && strings.contains(removed, "WORKFLOW_NOT_FOUND"), "case %d delete: %s", i, removed)
		} else {
			testing.expectf(t, !strings.contains(removed, `"accepted"`), "case %d delete: %s", i, removed)
		}
		delete(removed)
		web_public_close(w, context.allocator)
	}
	check_every_family_shares_one_context(t, f)
}

@(private = "file", thread_local)
instance_lists, session_lists, session_reads: int

@(private = "file")
one_instance :: proc(target: ins.Target, op: ins.Operation, allocator: mem.Allocator) -> (result: ins.Result) {
	result.allocator = allocator
	instance_lists += 1
	items, err := make([]ins.Instance, 1, allocator)
	if err != nil {
		result.error = .Resource
		return
	}
	items[0].identity, _ = ins.text_make("nightly")
	items[0].binding.workflow, _ = ins.text_make("report")
	items[0].revision = 3
	result.items = items
	return
}

@(private = "file")
unused_directory :: proc(ctx: rawptr, root: string, request: sd.Request) -> (page: sd.Page, ok: bool) {
	return
}

@(private = "file")
unused_snapshot :: proc(ctx: rawptr, root: string, id: u64) -> runhost.Snapshot_Read {
	return {}
}

@(private = "file")
unused_activity :: proc(ctx: rawptr, root: string, id: u64) -> runhost.Activity_Report {
	return {}
}

@(private = "file")
unused_family :: proc(ctx: rawptr, root: string, id: u64) -> (runhost.Session_View, sv.Code) {
	return {}, .Ok
}

@(private = "file")
public_session :: proc(ctx: rawptr, root: string, id: u64, a: mem.Allocator) -> runhost.Public_Session {
	session_reads += 1
	return {
		outcome = .Confirmed, id = id, root = id, revision = 3, step_limit = 4, cause = .Succeeded,
		workflow_id = strings.clone("flow", a), allocator = a,
	}
}

@(private = "file")
public_list :: proc(ctx: rawptr, root: string, request: ps.List_Request, a: mem.Allocator) -> (page: ps.Page, ok: bool) {
	session_lists += 1
	page.count = 1
	page.items[0] = {run_id = 2, status = .Paused}
	ps.row_set_workflow(&page.items[0], "flow")
	return page, true
}

@(private = "file")
FLOW :: `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

// Initialize a configuration root and adopt its default profile.
@(private = "file")
adopt_configuration :: proc(t: ^testing.T, root: string) -> bool {
	loc, reason := lc.resolve(root, "default")
	if !testing.expect_value(t, reason, lc.Reason.None) { return false }
	_, reason = lc.init(&loc)
	if !testing.expect_value(t, reason, lc.Reason.None) { return false }
	txn: lc.Owner_Txn
	if !testing.expect_value(t, lc.owner_begin(root, &txn), lc.Owner_Outcome.Admit) { return false }
	defer lc.owner_end(&txn)
	return testing.expect_value(t, lc.owner_commit(&txn), lc.Owner_Outcome.Admit)
}

// Probe, instances, public sessions, configuration, history, registry and
// console answer from one mounted context. A helper so that the listed test
// names stay exact.
@(private = "file")
check_every_family_shares_one_context :: proc(t: ^testing.T, f: ^Fixture) {
	config := config_of(f, {registry = true})
	config.store = {root = "/private/synthetic-store", scope = .User}
	config.grants.console = true
	config.services.roots[.Instances] = config.store.root
	config.services.roots[.Runs] = "/private/synthetic-runs"
	reads := Web_Public_Reads {
		instance = one_instance,
		sessions = {
			directory = unused_directory, snapshot = unused_snapshot, activity = unused_activity, family = unused_family,
			session = public_session, list = public_list,
		},
	}
	owner_only := posix.mode_t{.IRUSR, .IWUSR, .IXUSR}
	settings := child(t, f.base, "settings", owner_only)
	if !adopt_configuration(t, settings) { return }
	config.services.roots[.Config] = settings
	config.grants.config[0].name = "configuration"
	config.grants.config_count = 1
	flows := child(t, f.base, "flows", owner_only)
	source := strings.concatenate({flows, "/report.json"}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(source, transmute([]u8)string(FLOW)) == nil) { return }
	testing.expect(t, posix.chmod(strings.clone_to_cstring(source, context.temp_allocator), {.IRUSR, .IWUSR}) == .OK)
	config.console.sources[0], config.console.source_count = source, 1
	instance_lists, session_lists, session_reads = 0, 0, 0

	// A console source that does not exist fails after the catalog is open.
	partial := config
	partial.console.sources[0], partial.console.source_count = "/private/synthetic-absent/flow.json", 1
	refused, mounted := web_public_open_with(&partial, reads, context.allocator)
	testing.expect(t, !mounted && refused == nil)
	if mounted { web_public_close(refused, context.allocator) }

	w, ok := web_public_open_with(&config, reads, context.allocator)
	if !testing.expect(t, ok) { return }
	defer web_public_close(w, context.allocator)

	ALL :: `{"query":"{ webProbe { port instanceStore } list: workflowInstances sessions: workflowSessions progress: sessionProgress(sessionId: \"1\") history: workflowDefinitionHistory(workflowName: \"demo\") { auditId } workflows { workflows { workflowId } errors { code } } consoleInstances { revision } consoleInstance(identity: \"nightly\") { item { id } } opsOverview { workflows { sourceId workflowId scope } } configuration { revision } }"}`
	text, used := ask_family(t, w, &config, ALL)
	defer delete(text)
	for part in ([]string{
		`"webProbe":{"port":4100,"instanceStore":true}`,
		`"list":[{"identity":"nightly",`,
		`"sessions":[{"sessionId":"2","workflowId":"flow","status":"paused"}]`,
		`"progress":{"sessionId":"1","revision":"3","terminal":"succeeded","status":"completed"`,
		`"history":[]`,
		`"workflows":{"workflows":[],"errors":[]}`,
		`"consoleInstances":{"revision":3}`,
		`"consoleInstance":{"item":{"id":"nightly"}}`,
		`"opsOverview":{"workflows":[{"sourceId":"report","workflowId":"report","scope":"user"}]}`,
		`"configuration":{"revision":`,
	}) {
		testing.expectf(t, strings.contains(text, part), "%s lacks %s", text, part)
	}
	// includeChildren defaults to false, so no children are rolled up.
	testing.expect(t, !strings.contains(text, `"children"`) && !strings.contains(text, `"errors":[{`), text)
	testing.expect_value(t, used, u8(10))
	testing.expect_value(t, [3]int{instance_lists, session_lists, session_reads}, [3]int{5, 1, 1})

	instance_lists, session_lists, session_reads = 0, 0, 0
	chosen, chosen_used := ask_family(t, w, &config, `{"query":"query A { consoleInstances { revision } } query B { workflowSessions }","operationName":"B"}`)
	defer delete(chosen)
	testing.expect_value(t, chosen, `{"data":{"workflowSessions":[{"sessionId":"2","workflowId":"flow","status":"paused"}]}}`)
	testing.expect_value(t, chosen_used, u8(1))
	testing.expect_value(t, [3]int{instance_lists, session_lists, session_reads}, [3]int{0, 1, 0})

	instance_lists, session_lists, session_reads = 0, 0, 0
	for body in ([]string{
		`{"query":"query A { workflowSessions }","operationName":"Other"}`,
		// A bad argument type fails validation before any sibling is read, and
		// a value out of bounds is refused before its own service is entered.
		`{"query":"{ consoleInstances { revision } workflowSessions(limit: \"65\") }"}`,
		`{"query":"{ workflowSessions(limit: 65) }"}`,
	}) {
		reply, spent := ask_family(t, w, &config, body)
		defer delete(reply)
		testing.expectf(t, strings.contains(reply, `"errors"`) && !strings.contains(reply, `"data":{`), "answered %s", body)
		testing.expect_value(t, spent, u8(0))
	}

	// Either grant differing from the mounted launch refuses the request.
	others := [2]webhost.Graphql_Config{config, config}
	others[0].grants.catalog = {}
	others[1].grants.console = false
	for &other in others {
		attempt: lw.Graphql_Attempt
		_ = lw.graphql_head(&attempt, true, 0, 8)
		_ = lw.graphql_dispatch(&attempt, true, true)
		request := webhost.Graphql_Request {
			store = other.store, profile = other.profile, attempt = &attempt, ctx = w, services = &other.services,
			grants = other.grants, live = always_live, catalog_config = other.catalog_config, console = other.console,
		}
		body, answered := web_public_answer(&request, context.allocator)
		testing.expect(t, !answered && body == nil)
	}
	testing.expect_value(t, [3]int{instance_lists, session_lists, session_reads}, [3]int{0, 0, 0})
}

// The caller deletes the returned text.
@(private = "file")
ask_family :: proc(t: ^testing.T, w: ^Web_Public, config: ^webhost.Graphql_Config, body: string) -> (string, u8) {
	attempt: lw.Graphql_Attempt
	_ = lw.graphql_head(&attempt, true, 0, 8)
	_ = lw.graphql_dispatch(&attempt, true, true)
	request := webhost.Graphql_Request {
		body = transmute([]u8)body, port = 4100, store = config.store, profile = config.profile, attempt = &attempt, ctx = w,
		services = &config.services, grants = config.grants, live = always_live, catalog_config = config.catalog_config,
		console = config.console,
	}
	reply, ok := web_public_answer(&request, context.allocator)
	testing.expect(t, ok)
	return string(reply), attempt.used
}
