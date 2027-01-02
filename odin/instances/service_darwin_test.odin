#+test
#+build darwin
package instances

// Real private stores and definition files under the isolated TMPDIR of the
// test run. Run with ODIN_TEST_THREADS=1 because publish_cut is shared.

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import fp "../flowplan"
import x "../instanceexecution"
import d "decision"

PLAN :: `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
CHANGED_PLAN :: `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"changed"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
Fixture :: struct {
	root, definition: string,
}

@(private = "file")
cpath :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

@(private = "file")
put_file :: proc(t: ^testing.T, path, data: string, mode: u16 = 0o600) {
	posix.unlink(cpath(path))
	fd := posix.open(cpath(path), {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)mode)
	testing.expect(t, fd >= 0)
	if len(data) > 0 {
		testing.expect_value(t, int(posix.write(fd, raw_data(data), c.size_t(len(data)))), len(data))
	}
	testing.expect(t, posix.fchmod(fd, transmute(posix.mode_t)mode) == .OK)
	posix.close(fd)
}

// The real path, since the store refuses every symbolic link component.
@(private = "file")
fixture :: proc(t: ^testing.T) -> Fixture {
	base := posix.getenv("TMPDIR")
	if base == nil { testing.fail_now(t, "TMPDIR is required") }
	resolved: [1024]u8
	if posix.realpath(base, raw_data(resolved[:])) == nil { testing.fail_now(t, "TMPDIR is unresolved") }
	buf: [1100]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/instances.XXXXXX", string(cstring(raw_data(resolved[:])))))
	if posix.mkdtemp(raw_data(buf[:])) == nil { testing.fail_now(t, "cannot create the private directory") }
	dir := strings.clone(string(buf[:n]), context.temp_allocator)
	f := Fixture{fmt.tprintf("%s/store", dir), fmt.tprintf("%s/plan.json", dir)}
	testing.expect(t, posix.mkdir(cpath(f.root), transmute(posix.mode_t)u16(0o700)) == .OK)
	put_file(t, f.definition, PLAN)
	return f
}

@(private = "file")
target :: proc(f: Fixture, profile := "local", scope := Scope.User) -> Target {
	return {f.root, profile, scope}
}

@(private = "file")
create_op :: proc(f: Fixture, identity: string, expected: u64 = 0) -> Operation {
	return {verb = .Create, identity = identity, workflow = "report", display_name = "Nightly report", definition = f.definition, expected = expected}
}

// The error of one operation, releasing its result.
@(private = "file")
call :: proc(t: Target, op: Operation) -> (Error, u64) {
	r := execute(t, op)
	why, revision := r.error, r.revision
	if why == .None && len(r.items) == 1 { revision = r.items[0].revision }
	result_release(&r)
	return why, revision
}

@(private = "file")
expect :: proc(t: ^testing.T, to: Target, op: Operation, why: Error, revision: u64 = 0, loc := #caller_location) {
	got, at := call(to, op)
	testing.expect_value(t, got, why, loc = loc)
	testing.expect_value(t, at, revision, loc = loc)
}

@(private = "file")
image_of :: proc(f: Fixture) -> string {
	dir, device, why := open_root(f.root)
	if why != .None { return "unsafe" }
	defer close_fd(dir)
	image, read_why := read_image(dir, device, context.temp_allocator)
	if read_why != .None { return "unreadable" }
	return string(image)
}

// A synthetic admission. The context is the workflow that may be admitted.
@(private = "file")
admit_named :: proc(ctx: rawptr, workflow: string, selector: Workflow_Scope) -> (Binding, Error) {
	if workflow != (cast(^string)ctx)^ { return {}, .Definition_Denied }
	binding: Binding
	binding.workflow, _ = text_make(workflow)
	binding.revision[0] = workflow[0]
	return binding, .None
}

@(private = "file")
patch_of :: proc(t: ^testing.T, text: string) -> json.Value {
	value, err := json.parse(transmute([]u8)text, .JSON, true, context.temp_allocator)
	testing.expect(t, err == .None)
	testing.expect(t, configuration_patch_ok(&value))
	return value
}

@(private = "file")
document_of :: proc(f: Fixture, identity: string) -> (string, int) {
	image := image_of(f)
	db, version, why := db_from_image(transmute([]u8)image)
	if why != .None { return "unreadable", 0 }
	defer sqlite3_close(db)
	if !has_configurations(version) { return "", version }
	profile, _ := text_make("local")
	name, _ := text_make(identity)
	document, read_why := db_document(db, &profile, .User, &name, context.temp_allocator)
	return document if read_why == .None else "unreadable", version
}

@(test)
configuration_patches_persist_and_project_only_keys :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	allowed := "report"
	create := Operation {
		verb = .Create, identity = "alpha", workflow = "report", keep_name = true, expectation = .Implicit,
		admit = admit_named, admit_ctx = &allowed,
		configuration = patch_of(t, `{"workingDirectory":"/synthetic","defaultVariables":{"a":1,"n":null},"nodePatches":{"n":{"model":"m","effort":"low","executionBackend":"museAcpAgent"}}}`),
	}
	expect(t, to, create, .None, 1)
	document, version := document_of(f, "alpha")
	testing.expect_value(t, version, 4)
	testing.expect_value(t, document, `{"defaultVariables":{"a":1,"n":null},"nodePatches":{"n":{"effort":"low","executionBackend":"muse-acp-agent","model":"m"}},"workingDirectory":"/synthetic"}`)

	update := Operation {
		verb = .Update, identity = "alpha", keep_name = true, expectation = .Implicit, admit = admit_named, admit_ctx = &allowed,
		configuration = patch_of(t, `{"defaultVariables":{"b":true},"nodePatches":{"n":{"effort":"high"}},"environmentResolution":{"sources":[{"id":"s","names":["A"],"command":["x"]}]}}`),
	}
	result := execute(to, update)
	testing.expect_value(t, result.error, Error.None)
	if len(result.keys) == 1 {
		keys := &result.keys[0]
		testing.expect(t, keys.defaults.count == 3 && key_name(&keys.defaults, 0) == "a" && key_name(&keys.defaults, 1) == "b")
		testing.expect(t, keys.patches.count == 1 && key_name(&keys.patches, 0) == "n")
	} else {
		testing.expect(t, false)
	}
	result_release(&result)
	document, _ = document_of(f, "alpha")
	testing.expect_value(t, document, `{"defaultVariables":{"a":1,"b":true,"n":null},"environmentResolution":{"required":[],"sources":[{"command":["x"],"format":"json","id":"s","names":["A"],"timeoutSeconds":30}]},"nodePatches":{"n":{"effort":"high","executionBackend":"muse-acp-agent","model":"m"}},"workingDirectory":"/synthetic"}`)

	before := strings.clone(image_of(f), context.temp_allocator)
	stale := update
	stale.expectation, stale.expected = .Explicit, 1
	expect(t, to, stale, .Stale)
	moved := update
	moved.workflow, moved.has_workflow = "other", true
	expect(t, to, moved, .Definition_Denied)
	testing.expect(t, image_of(f) == before)

	allowed = "other"
	expect(t, to, moved, .None, 3)
	rebound := execute(to, {verb = .Show, identity = "alpha"})
	testing.expect(t, len(rebound.items) == 1 && text_string(&rebound.items[0].binding.workflow) == "other")
	result_release(&rebound)

	expect(t, to, {verb = .Remove, identity = "alpha", expectation = .Implicit}, .None, 4)
	document, _ = document_of(f, "alpha")
	testing.expect_value(t, document, "")
	allowed = "report"
	create.configuration = nil
	expect(t, to, create, .None, 5)
	document, _ = document_of(f, "alpha")
	testing.expect_value(t, document, "")
}

@(test)
configuration_refuses_unknown_and_unbounded_members :: proc(t: ^testing.T) {
	for text in ([]string {
		`{"other":1}`,
		`{"workingDirectory":1}`,
		`{"nodePatches":{"n":{"effort":"max"}}}`,
		`{"nodePatches":{"n":{"sandbox":{"unknown":true}}}}`,
		`{"environmentResolution":{"sources":[{"id":"s","names":[]}]}}`,
		`{"defaultVariables":{"a":[[[[[[[[[1]]]]]]]]]}}`,
	}) {
		value, err := json.parse(transmute([]u8)text, .JSON, true, context.temp_allocator)
		testing.expect(t, err == .None)
		testing.expectf(t, !configuration_patch_ok(&value), "accepted %s", text)
	}
}

@(private = "file")
admitted :: proc(t: ^testing.T, text: string) -> (json.Value, bool) {
	value, err := json.parse(transmute([]u8)text, .JSON, true, context.temp_allocator)
	testing.expectf(t, err == .None, "not JSON %s", text)
	ok := configuration_patch_ok(&value)
	return value, ok
}

@(private = "file")
node_patch :: proc(member: string) -> string {
	return strings.concatenate({`{"nodePatches":{"n":{`, member, `}}}`}, context.temp_allocator)
}

@(private = "file")
sandbox_patch :: proc(members: string) -> string {
	return node_patch(strings.concatenate({`"sandbox":{`, members, `}`}, context.temp_allocator))
}

@(private = "file")
contained :: proc(container: string) -> string {
	return sandbox_patch(strings.concatenate({`"backend":"container","container":`, container}, context.temp_allocator))
}

@(private = "file")
source_timeout :: proc(seconds: string) -> string {
	return strings.concatenate({`{"environmentResolution":{"sources":[{"id":"s","names":[],"command":[],"timeoutSeconds":`, seconds, `}]}}`}, context.temp_allocator)
}

@(test)
configuration_enforces_historical_nested_rules :: proc(t: ^testing.T) {
	accepted := []string {
		`{"workingDirectory":null,"nodePatches":null,"defaultVariables":{"a":null}}`,
		source_timeout("1"),
		source_timeout("0.5"),
		contained(`"default"`),
		contained(`{}`),
		contained(`{"runtime":"default"}`),
		contained(`{"runtime":"podman","image":"example:local"}`),
		contained(`{"profile":"Build-Linux","image":"example:local","runnerPath":"/usr/bin/podman"}`),
		contained(`{"mounts":[{"source":"/a","target":"/x"},{"source":"b","target":"/y"}]}`),
		sandbox_patch(`"readPaths":["/tmp"],"environment":["PATH"]`),
		sandbox_patch(`"backend":"container","ephemeralHome":true,"credentialEnvironment":{"SECRET":"tokens/session"}`),
		sandbox_patch(`"credentials":[{"source":"/tmp/a","homePath":"a"},{"source":"/tmp/b","homePath":"ab"}]`),
		sandbox_patch(`"admission":{"directoryEnvironment":"DIR","capacity":64,"weight":64,"waitTimeoutSeconds":3600,"minimumRemainingSeconds":0}`),
		contained(strings.concatenate({`{"profile":"`, strings.repeat("p", PROFILE_BYTES, context.temp_allocator), `"}`}, context.temp_allocator)),
		sandbox_patch(`"backend":"container","ephemeralHome":true`),
	}
	for text in accepted {
		_, ok := admitted(t, text)
		testing.expectf(t, ok, "refused %s", text)
	}
	refused := []string {
		`{"nodePatches":{"n":null}}`,
		node_patch(`"model":null`),
		node_patch(`"agentSandbox":null`),
		node_patch(`"model":""`),
		node_patch(`"model":"  "`),
		`{"environmentResolution":{"required":null}}`,
		source_timeout("0"),
		source_timeout("-1"),
		source_timeout("-0.5"),
		source_timeout("null"),
		contained(`{"runtime":null}`),
		contained(`{"runtime":"default","image":"example:local"}`),
		contained(`{"runtime":"default","runnerPath":"/usr/bin/podman"}`),
		contained(`{"runtime":"default","profile":"Build-Linux"}`),
		contained(`{"runtime":"podman","profile":"Build-Linux"}`),
		contained(`{"profile":"default"}`),
		contained(`{"profile":"../name"}`),
		contained(`{"profile":"-name"}`),
		contained(`{"image":""}`),
		contained(`{"image":"-local"}`),
		contained(`{"image":"a b"}`),
		contained(`{"runnerPath":"podman"}`),
		contained(`{"runnerPath":"/"}`),
		contained(`{"runnerPath":"/usr/../bin/podman"}`),
		contained(`{"mounts":[{"source":"/","target":"/x"}]}`),
		contained(`{"mounts":[{"source":"/a","target":"x"}]}`),
		contained(`{"mounts":[{"source":"/a","target":"/x/.."}]}`),
		contained(`{"mounts":[{"source":"/a:b","target":"/x"}]}`),
		contained(`{"mounts":[{"source":"/a","target":"/x,y"}]}`),
		contained(`{"mounts":[{"source":"/a","target":"/x"},{"source":"/b","target":"/y/../x"}]}`),
		sandbox_patch(`"backend":"seatbelt","container":"default"`),
		sandbox_patch(`"container":"default"`),
		sandbox_patch(`"readPaths":["/"]`),
		sandbox_patch(`"writePaths":["relative"]`),
		sandbox_patch(`"credentialPaths":["/a/.."]`),
		sandbox_patch(`"credentials":[{"source":"a","homePath":"a"}]`),
		sandbox_patch(`"credentials":[{"source":"/tmp/a","homePath":"/a"}]`),
		sandbox_patch(`"credentials":[{"source":"/tmp/a","homePath":"a/../b"}]`),
		sandbox_patch(`"credentials":[{"source":"/tmp/a","homePath":"a"},{"source":"/tmp/b","homePath":"a/b"}]`),
		sandbox_patch(`"environment":["HOME"]`),
		sandbox_patch(`"environment":["LD_PRELOAD"]`),
		sandbox_patch(`"environment":["BAD-NAME"]`),
		sandbox_patch(`"credentialEnvironment":{"SECRET":"a"}`),
		sandbox_patch(`"backend":"container","ephemeralHome":true,"environment":["SECRET"],"credentialEnvironment":{"SECRET":"a"}`),
		sandbox_patch(`"ephemeralHome":true`),
		sandbox_patch(`"backend":"container","ephemeralHome":true,"writePaths":["/tmp"]`),
		sandbox_patch(`"backend":"container","ephemeralHome":true,"container":{"mounts":[{"source":"/tmp","target":"/data","readOnly":false}]}`),
		sandbox_patch(`"admission":{"directoryEnvironment":"1","capacity":1}`),
		sandbox_patch(`"admission":{"directoryEnvironment":"DIR","capacity":0}`),
		sandbox_patch(`"admission":{"directoryEnvironment":"DIR","capacity":65}`),
		sandbox_patch(`"admission":{"directoryEnvironment":"DIR","capacity":1,"weight":2}`),
		sandbox_patch(`"admission":{"directoryEnvironment":"DIR","capacity":1,"waitTimeoutSeconds":0}`),
		sandbox_patch(`"admission":{"directoryEnvironment":"DIR","capacity":1,"minimumRemainingSeconds":3601}`),
		`{"environmentResolution":{"sources":[null]}}`,
		node_patch(`"sandbox":null`),
		sandbox_patch(`"admission":null`),
		sandbox_patch(`"credentials":[null]`),
		contained(`null`),
		contained(`{"mounts":[null]}`),
		contained(`{"unknown":true}`),
		contained(`{"mounts":[{"source":"/a"}]}`),
		contained(`{"mounts":[{"source":"","target":"/x"}]}`),
		contained(strings.concatenate({`{"profile":"`, strings.repeat("p", PROFILE_BYTES + 1, context.temp_allocator), `"}`}, context.temp_allocator)),
		contained(`{"image":"a\u00a0b"}`),
		contained(`{"runnerPath":"/usr/bin/pod\u007fman"}`),
		sandbox_patch(`"readPaths":["/tmp/a\u0001"]`),
		sandbox_patch(`"environment":["TMPDIR"]`),
		sandbox_patch(`"environment":["DYLD_INSERT_LIBRARIES"]`),
		sandbox_patch(`"environment":["RIELA_ADDON_STATE_DIR"]`),
		sandbox_patch(`"backend":"container","ephemeralHome":true,"credentialEnvironment":{"HOME":"a"}`),
		sandbox_patch(`"backend":"container","ephemeralHome":true,"credentialEnvironment":{"SECRET":"a//b"}`),
		sandbox_patch(`"backend":"container","ephemeralHome":true,"credentialEnvironment":{"SECRET":"a/./b"}`),
		sandbox_patch(`"backend":"container","ephemeralHome":true,"credentialEnvironment":{"FIRST":"a","SECOND":"a/b"}`),
		sandbox_patch(`"backend":"container","ephemeralHome":true,"credentials":[{"source":"/tmp/a","homePath":"a"}]`),
		sandbox_patch(`"backend":"container","ephemeralHome":true,"credentialPaths":["/tmp/a"]`),
		sandbox_patch(`"admission":{"capacity":1}`),
		sandbox_patch(`"admission":{"directoryEnvironment":"DIR","capacity":1,"weight":0}`),
		sandbox_patch(`"admission":{"directoryEnvironment":"DIR","capacity":1,"waitTimeoutSeconds":3601}`),
	}
	for text in refused {
		_, ok := admitted(t, text)
		testing.expectf(t, !ok, "accepted %s", text)
	}
	padded, ok := admitted(t, node_patch(`"model":"  m "`))
	testing.expect(t, ok)
	document, why := configuration_merge("", padded, context.temp_allocator)
	testing.expect_value(t, why, Error.None)
	testing.expect_value(t, document, `{"nodePatches":{"n":{"model":"m"}}}`)
}

// Replace the stored document of the key "kept" behind the service.
@(private = "file")
tamper :: proc(t: ^testing.T, f: Fixture, image, document: string) {
	db, _, why := db_from_image(transmute([]u8)image)
	testing.expect_value(t, why, Error.None)
	if why != .None { return }
	defer _ = sqlite3_close(db)
	profile, _ := text_make("local")
	name, _ := text_make("kept")
	testing.expect(t, db_set_document(db, &profile, .User, &name, document))
	size: i64
	data := sqlite3_serialize(db, "main", &size, 0)
	testing.expect(t, data != nil)
	if data == nil { return }
	defer sqlite3_free(data)
	put_file(t, fmt.tprintf("%s/%s", f.root, IMAGE_NAME), string(([^]u8)(data)[:int(size)]))
}

@(test)
configuration_refuses_corrupt_stored_documents :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	made := create_op(f, "kept")
	made.configuration = directory_patch(t, "/held")
	expect(t, to, made, .None, 1)
	good := strings.clone(image_of(f), context.temp_allocator)
	patches := []string {
		`{"defaultVariables":{"a":1}}`,
		`{"nodePatches":{"n":{"effort":"low"}}}`,
		`{"workingDirectory":"/next"}`,
	}
	for document in ([]string {
		`{"defaultVariables":1}`,
		`{"defaultVariables":[]}`,
		`{"nodePatches":"x"}`,
		`{"nodePatches":{"n":1}}`,
		`{"nodePatches":{"n":null}}`,
	}) {
		tamper(t, f, good, document)
		before := strings.clone(image_of(f), context.temp_allocator)
		testing.expectf(t, before != good, "not stored %s", document)
		expect(t, to, {verb = .Show, identity = "kept"}, .Corrupt)
		expect(t, to, {verb = .List}, .Corrupt)
		for text in patches {
			patch := patch_of(t, text)
			merged, why := configuration_merge(document, patch, context.temp_allocator)
			testing.expectf(t, why == .Corrupt && merged == "", "merged %s over %s", text, document)
			expect(t, to, configured_update(patch_of(t, text)), .Corrupt)
		}
		testing.expectf(t, image_of(f) == before, "changed %s", document)
	}
}

@(test)
lifecycle_binds_the_admitted_plan :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	source := PLAN
	plan, diagnostic := fp.compile(transmute([]u8)source, nil, context.allocator)
	testing.expect(t, diagnostic.code == .None)
	summary, ok := fp.summary(&plan)
	testing.expect(t, ok)
	want_revision, want_instance := summary.revision, summary.instance
	fp.release(&plan)

	created := execute(to, create_op(f, "nightly"))
	testing.expect_value(t, created.error, Error.None)
	testing.expect_value(t, len(created.items), 1)
	if len(created.items) == 1 {
		testing.expect(t, created.items[0].binding.revision == want_revision)
		testing.expect(t, created.items[0].binding.instance == want_instance)
		testing.expect_value(t, text_string(&created.items[0].binding.workflow), "report")
	}
	result_release(&created)

	put_file(t, f.definition, CHANGED_PLAN)
	expect(t, to, {verb = .Update, identity = "nightly", display_name = "Daily report", expected = 1}, .None, 2)
	shown := execute(to, {verb = .Show, identity = "nightly"})
	testing.expect_value(t, shown.error, Error.None)
	if len(shown.items) == 1 {
		testing.expect(t, shown.items[0].binding.revision == want_revision)
		testing.expect(t, shown.items[0].binding.instance == want_instance)
		testing.expect_value(t, text_string(&shown.items[0].display_name), "Daily report")
	}
	result_release(&shown)

	removed := execute(to, {verb = .Remove, identity = "nightly", expected = 2})
	testing.expect(t, removed.error == .None && removed.removed && removed.revision == 3)
	result_release(&removed)
	expect(t, to, {verb = .Show, identity = "nightly"}, .Not_Found, 3)
	expect(t, to, {verb = .Show, identity = "unknown"}, .Not_Found)
	expect(t, to, {verb = .Remove, identity = "nightly", expected = 3}, .Not_Found)
	expect(t, to, create_op(f, "nightly", 0), .Stale)
	expect(t, to, create_op(f, "nightly", 3), .None, 4)
	before := image_of(f)
	for old in u64(0) ..< 4 {
		expect(t, to, {verb = .Update, identity = "nightly", display_name = "Old writer", expected = old}, .Stale)
		expect(t, to, {verb = .Remove, identity = "nightly", expected = old}, .Stale)
	}
	expect(t, to, create_op(f, "nightly", 4), .Already_Exists)
	testing.expect(t, image_of(f) == before)
}

@(test)
partitions_are_independent_and_pages_are_bytewise :: proc(t: ^testing.T) {
	f := fixture(t)
	for to in ([]Target{target(f), target(f, "local", .Project), target(f, "other")}) {
		expect(t, to, create_op(f, "same"), .None, 1)
	}
	expect(t, target(f), {verb = .Update, identity = "same", display_name = "Only user", expected = 1}, .None, 2)
	expect(t, target(f, "local", .Project), {verb = .Show, identity = "same"}, .None, 1)
	expect(t, target(f, "other"), {verb = .Show, identity = "same"}, .None, 1)
	expect(t, target(f, "absent"), {verb = .Show, identity = "same"}, .Not_Found)
	to := target(f, "pages")
	for identity in ([]string{"b", "a", "B", "10", "9"}) { expect(t, to, create_op(f, identity), .None, 1) }
	first := execute(to, {verb = .List, limit = 3, has_limit = true})
	testing.expect(t, first.error == .None && first.has_more && len(first.items) == 3)
	if len(first.items) == 3 {
		for want, i in ([]string{"10", "9", "B"}) { testing.expect_value(t, text_string(&first.items[i].identity), want) }
	}
	result_release(&first)
	rest := execute(to, {verb = .List, after = "B", has_after = true})
	testing.expect(t, rest.error == .None && !rest.has_more && len(rest.items) == 2)
	result_release(&rest)
	none := execute(to, {verb = .List, workflow = "elsewhere", has_workflow = true})
	testing.expect(t, none.error == .None && !none.has_more && len(none.items) == 0)
	result_release(&none)
}

@(test)
admission_refusals_leave_the_image_unchanged :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	expect(t, to, create_op(f, "kept"), .None, 1)
	before := image_of(f)
	wrong := create_op(f, "next")
	wrong.workflow = "other"
	expect(t, to, wrong, .Workflow_Mismatch)
	cases := []struct {
		data: string,
		why:  Error,
	} {
		{"", .Invalid_Definition},
		{"{", .Invalid_Definition},
		// An agent cannot be the entry step, so compilation fails before admission.
		{`{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, .Invalid_Definition},
		{`{"format":"noko-plan-1","id":"report","requires":["local"],"entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, .Definition_Denied},
		{`{"format":"noko-plan-1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":{"param":"p"}}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[],"parameters":[{"name":"p","type":"text"}]}`, .Invalid_Definition},
		{`{"format":"noko-local-v1","id":"report","grants":["write"],"entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`, .Invalid_Definition},
	}
	for item in cases {
		put_file(t, f.definition, item.data)
		expect(t, to, create_op(f, "next"), item.why)
	}
	put_file(t, f.definition, PLAN, 0o644)
	expect(t, to, create_op(f, "next"), .Unsafe)
	put_file(t, f.definition, PLAN)
	link := fmt.tprintf("%s.link", f.definition)
	testing.expect(t, posix.symlink(cpath(f.definition), cpath(link)) == .OK)
	linked := create_op(f, "next")
	linked.definition = link
	expect(t, to, linked, .Unsafe)
	linked.definition = fmt.tprintf("%s.absent", f.definition)
	expect(t, to, linked, .Invalid_Definition)
	linked.definition = "relative.json"
	expect(t, to, linked, .Invalid_Input)
	testing.expect(t, image_of(f) == before)
}

@(test)
corrupt_and_unsafe_stores_fail_closed :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	list := Operation{verb = .List}
	expect(t, to, list, .None)
	testing.expect_value(t, image_of(f), "")
	expect(t, to, create_op(f, "kept"), .None, 1)
	good := strings.clone(image_of(f), context.temp_allocator)
	path := fmt.tprintf("%s/%s", f.root, IMAGE_NAME)
	// An abandoned stage is data that nobody reads.
	put_file(t, fmt.tprintf("%s/instances.stage.0.0.0", f.root), "partial")
	expect(t, to, {verb = .Show, identity = "kept"}, .None, 1)
	for bad in ([]string{"", "not a database", good[:len(good) / 2]}) {
		put_file(t, path, bad)
		expect(t, to, list, .Corrupt)
		expect(t, to, create_op(f, "next"), .Corrupt)
		testing.expect(t, bad == "" || image_of(f) == bad)
	}
	put_file(t, path, good, 0o644)
	expect(t, to, list, .Unsafe)
	put_file(t, path, good)
	hard := fmt.tprintf("%s/second", f.root)
	testing.expect(t, posix.link(cpath(path), cpath(hard)) == .OK)
	expect(t, to, list, .Unsafe)
	posix.unlink(cpath(hard))
	posix.unlink(cpath(path))
	testing.expect(t, posix.symlink(cpath(f.definition), cpath(path)) == .OK)
	expect(t, to, list, .Unsafe)
	posix.unlink(cpath(path))
	put_file(t, path, good)
	testing.expect(t, posix.chmod(cpath(f.root), transmute(posix.mode_t)u16(0o750)) == .OK)
	expect(t, to, list, .Unsafe)
	testing.expect(t, posix.chmod(cpath(f.root), transmute(posix.mode_t)u16(0o700)) == .OK)
	link := fmt.tprintf("%s.link", f.root)
	testing.expect(t, posix.symlink(cpath(f.root), cpath(link)) == .OK)
	expect(t, {link, "local", .User}, list, .Unsafe)
	expect(t, {fmt.tprintf("%s/../store", f.root), "local", .User}, list, .Invalid_Input)
	expect(t, {fmt.tprintf("%s.absent", f.root), "local", .User}, list, .Unsafe)
	expect(t, to, {verb = .Show, identity = "kept"}, .None, 1)
}

@(test)
publication_faults_keep_a_complete_image :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	expect(t, to, create_op(f, "kept"), .None, 1)
	revision: u64 = 1
	for cut in 1 ..= 6 {
		before := strings.clone(image_of(f), context.temp_allocator)
		publish_cut = cut
		why, _ := call(to, {verb = .Update, identity = "kept", display_name = "Renamed", expected = revision})
		if cut <= 4 {
			testing.expect_value(t, why, Error.IO)
			testing.expect(t, image_of(f) == before)
		} else {
			testing.expect_value(t, why, Error.Indeterminate)
			revision += 1
		}
		// Reopen and show before any retry. A blind retry at the old revision is stale.
		expect(t, to, {verb = .Show, identity = "kept"}, .None, revision)
		if cut > 4 {
			expect(t, to, {verb = .Update, identity = "kept", display_name = "Renamed", expected = revision - 1}, .Stale)
		}
	}
	testing.expect_value(t, publish_cut, 0)
}

@(private = "file")
Failing :: struct {
	backing:      mem.Allocator,
	remaining:    int,
	outstanding:  int,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	state := cast(^Failing)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if state.remaining == 0 { return nil, .Out_Of_Memory }
		state.remaining -= 1
	}
	out, err := state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
	if err == nil {
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed: if size > 0 { state.outstanding += 1 }
		case .Resize, .Resize_Non_Zeroed: if old == nil && size > 0 { state.outstanding += 1 }
		case .Free: if old != nil { state.outstanding -= 1 }
		}
	}
	return out, err
}

@(test)
allocation_failures_return_no_partial_owner :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	expect(t, to, create_op(f, "kept"), .None, 1)
	ops := []Operation{{verb = .Show, identity = "kept"}, {verb = .List}, create_op(f, "next")}
	for op in ops {
		succeeded := false
		for budget in 0 ..< 200 {
			before := strings.clone(image_of(f), context.temp_allocator)
			state := Failing{backing = context.allocator, remaining = budget}
			r := execute(to, op, mem.Allocator{failing_proc, &state})
			why := r.error
			if why != .None {
				testing.expect(t, r.items == nil)
				testing.expect(t, image_of(f) == before)
			}
			result_release(&r)
			testing.expect_value(t, state.outstanding, 0)
			if why == .None {
				succeeded = true
				break
			}
		}
		testing.expect(t, succeeded)
	}
}

@(test)
capacity_counts_deleted_keys :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	db, why := db_create()
	testing.expect_value(t, why, Error.None)
	row := Row{scope = .User, deleted = true, revision = 2}
	row.profile, _ = text_make("local")
	for i in 0 ..< MAX_ROWS {
		row.identity, _ = text_make(fmt.tprintf("k%d", i))
		testing.expect(t, db_write(db, &row, false, false, 0))
	}
	size: i64
	data := sqlite3_serialize(db, "main", &size, 0)
	testing.expect(t, data != nil)
	put_file(t, fmt.tprintf("%s/%s", f.root, IMAGE_NAME), string(([^]u8)(data)[:int(size)]))
	sqlite3_free(data)
	_ = sqlite3_close(db)
	expect(t, to, create_op(f, "one-more"), .Limit)
	expect(t, to, create_op(f, "k7", 2), .None, 3)
}

@(private = "file")
variables :: proc(item: ^Instance) -> string {
	b := strings.builder_make(context.temp_allocator)
	at := 0
	for {
		entry, ok := env_next(&item.env, &at)
		if !ok { break }
		fmt.sbprintf(&b, "%s=%s;", entry.name, entry.value)
	}
	return strings.to_string(b)
}

@(test)
structured_patches_keep_omitted_members :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	made := create_op(f, "a")
	made.env = {{"KEEP", "one"}, {"CHANGE", "two"}}
	made.workflow_scope, made.has_workflow_scope = .Project, true
	expect(t, to, made, .None, 1)
	expect(t, to, {verb = .Update, identity = "a", keep_name = true, env = {{"CHANGE", "three"}, {"ADD", ""}}, expected = 1}, .None, 2)
	expect(t, to, {verb = .Update, identity = "a", display_name = "Renamed", expected = 2}, .None, 3)
	shown := execute(to, {verb = .Show, identity = "a"})
	defer result_release(&shown)
	testing.expect_value(t, shown.error, Error.None)
	if shown.error != .None { return }
	testing.expect_value(t, variables(&shown.items[0]), "ADD=;CHANGE=three;KEEP=one;")
	testing.expect_value(t, text_string(&shown.items[0].display_name), "Renamed")
	testing.expect_value(t, shown.items[0].workflow_scope, Workflow_Scope.Project)

	before := strings.clone(image_of(f), context.temp_allocator)
	expect(t, to, {verb = .Update, identity = "a", keep_name = true, env = {{"KEEP", "stale"}}, expected = 2}, .Stale)
	expect(t, to, {verb = .Update, identity = "a", keep_name = true, workflow_scope = .User, has_workflow_scope = true, expected = 3}, .Unsupported)
	expect(t, to, {verb = .Update, identity = "a", keep_name = true, workflow = "other", has_workflow = true, expected = 3}, .Unsupported)
	expect(t, to, {verb = .Update, identity = "a", keep_name = true, env = {{"BAD-NAME", "x"}}, expected = 3}, .Invalid_Input)
	// A selector constraint hides the row and never widens visibility.
	expect(t, to, {verb = .Show, identity = "a", workflow_scope = .Auto, has_workflow_scope = true}, .Not_Found)
	expect(t, to, {verb = .Remove, identity = "a", workflow_scope = .User, has_workflow_scope = true, expected = 3}, .Not_Found)
	testing.expect(t, image_of(f) == before)
	expect(t, to, {verb = .Show, identity = "a", workflow_scope = .Project, has_workflow_scope = true}, .None, 3)
}

// A store written before the selector and environment columns existed.
@(private = "file")
put_version_one :: proc(t: ^testing.T, f: Fixture) {
	db, ok := db_new()
	testing.expect(t, ok)
	defer _ = sqlite3_close(db)
	testing.expect(t, db_exec(db, SCHEMA_V1) && db_exec(db, "PRAGMA application_id=1313424969") && db_exec(db, "PRAGMA user_version=1"))
	testing.expect(t, db_exec(db, "INSERT INTO instances VALUES('local',0,'live',0,4,'report','Old name',zeroblob(32),zeroblob(32))"))
	testing.expect(t, db_exec(db, "INSERT INTO instances VALUES('local',0,'gone',1,7,NULL,NULL,NULL,NULL)"))
	size: i64
	data := sqlite3_serialize(db, "main", &size, 0)
	testing.expect(t, data != nil)
	if data == nil { return }
	defer sqlite3_free(data)
	put_file(t, fmt.tprintf("%s/%s", f.root, IMAGE_NAME), string(([^]u8)(data)[:int(size)]))
}

@(test)
version_one_images_convert_on_write :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	put_version_one(t, f)
	before := strings.clone(image_of(f), context.temp_allocator)
	shown := execute(to, {verb = .Show, identity = "live"})
	defer result_release(&shown)
	testing.expect_value(t, shown.error, Error.None)
	if shown.error != .None { return }
	testing.expect_value(t, shown.items[0].workflow_scope, Workflow_Scope.User)
	testing.expect(t, image_of(f) == before, "a read converted the image")
	expect(t, to, {verb = .Update, identity = "live", keep_name = true, env = {{"A", "1"}}, expected = 4}, .None, 5)
	testing.expect(t, image_of(f) != before)
	after := execute(to, {verb = .Show, identity = "live"})
	defer result_release(&after)
	testing.expect_value(t, after.error, Error.None)
	if after.error != .None { return }
	testing.expect_value(t, text_string(&after.items[0].display_name), "Old name")
	testing.expect(t, after.items[0].binding == shown.items[0].binding)
	expect(t, to, {verb = .Show, identity = "gone"}, .Not_Found, 7)
}

@(test)
public_inputs_are_bounded :: proc(t: ^testing.T) {
	long: [129]u8
	for &b in long { b = 'a' }
	bearer := string(long[:64])
	testing.expect(t, public_id(string(long[:128])) && !public_id(string(long[:129])))
	for bad in ([]string{"", ".", "..", "a/b", "a b", "é", bearer}) { testing.expect(t, !public_id(bad)) }
	testing.expect(t, public_label("Nightly report 2.0_x-y"))
	for bad in ([]string{"", " ", " a", "a ", "a\nb", "a\"b", bearer}) { testing.expect(t, !public_label(bad)) }
	for good in ([]string{"0", "1", "9223372036854775807"}) {
		_, ok := parse_revision(good)
		testing.expect(t, ok)
	}
	for bad in ([]string{"", "00", "01", "+1", "-1", "1 ", "9223372036854775808", "99999999999999999999"}) {
		_, ok := parse_revision(bad)
		testing.expect(t, !ok)
	}
}

@(private = "file")
Seen :: struct {
	calls: int,
	row:   Projection,
}

@(private = "file")
record_projection :: proc(user: rawptr, row: ^Projection) {
	seen := (^Seen)(user)
	seen.calls += 1
	seen.row = row^
}

@(private = "file")
Contention :: struct {
	to:  Target,
	why: Error,
}

// A writer that arrives while the projection is being visited.
@(private = "file")
write_during_projection :: proc(user: rawptr, _: ^Projection) {
	contention := (^Contention)(user)
	contention.why, _ = call(contention.to, {verb = .Remove, identity = "alpha", expected = 1})
}

// Checks that every block is zero when it is released and counts live blocks.
@(private = "file")
Scrubbed :: struct {
	backing:            mem.Allocator,
	live, frees, dirty: int,
	last_free_size:     int,
}

@(private = "file")
scrubbed :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	state := (^Scrubbed)(data)
	if mode == .Free && old_memory != nil {
		state.frees += 1
		state.live -= 1
		state.last_free_size = old_size
		for b in ([^]u8)(old_memory)[:old_size] {
			if b != 0 {
				state.dirty += 1
				break
			}
		}
	}
	out, err := state.backing.procedure(state.backing.data, mode, size, alignment, old_memory, old_size, location)
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && err == nil && size > 0 {state.live += 1}
	return out, err
}

@(test)
names_projection_is_locked_and_value_free :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	op := create_op(f, "alpha")
	env := [?]Env_Var{{"b_name", "synthetic-value-one"}, {"A_NAME", "synthetic-value-two"}}
	op.env = env[:]
	expect(t, to, op, .None, 1)
	before := image_of(f)

	seen: Seen
	testing.expect_value(t, project(to, "alpha", record_projection, &seen), Error.None)
	testing.expect(t, seen.calls == 1 && seen.row.count == 2 && seen.row.revision == 1)
	testing.expect_value(t, string(seen.row.names[0].b[:seen.row.names[0].n]), "A_NAME")
	testing.expect_value(t, string(seen.row.names[1].b[:seen.row.names[1].n]), "b_name")
	testing.expect_value(t, image_of(f), before)

	// The writer lock is held through visit, so a concurrent removal is refused.
	contention := Contention{to = to}
	testing.expect_value(t, project(to, "alpha", write_during_projection, &contention), Error.None)
	testing.expect_value(t, contention.why, Error.Busy)
	testing.expect_value(t, image_of(f), before)

	// A pinned read refuses another root with identical bytes before its lock.
	pin, pin_why := root_identity(f.root)
	testing.expect_value(t, pin_why, Error.None)
	kept := fmt.tprintf("%s.kept", f.root)
	if posix.rename(cpath(f.root), cpath(kept)) != 0 { testing.fail_now(t, "cannot move the store aside") }
	testing.expect(t, posix.mkdir(cpath(f.root), transmute(posix.mode_t)u16(0o700)) == .OK)
	substitute := fmt.tprintf("%s/%s", f.root, IMAGE_NAME)
	put_file(t, substitute, before)
	other: Seen
	{
		dir, _, root_why := open_root(f.root)
		testing.expect_value(t, root_why, Error.None)
		if root_why != .None { return }
		defer _ = close_fd(dir)
		testing.expect_value(t, lock_writer(dir), Error.None)
		// Without a pin the read reaches the held lock.
		testing.expect_value(t, project(to, "alpha", record_projection, &other), Error.Busy)
		testing.expect_value(t, project_pinned(to, "alpha", pin, record_projection, &other), Error.Unsafe)
		testing.expect_value(t, other.calls, 0)
		testing.expect_value(t, image_of(f), before)
	}
	testing.expect(t, posix.unlink(cpath(substitute)) == .OK && posix.rmdir(cpath(f.root)) == .OK)
	if posix.rename(cpath(kept), cpath(f.root)) != 0 { testing.fail_now(t, "cannot restore the store") }

	// The pinned root is read once, names only, with every owned block wiped.
	state := Scrubbed{backing = context.allocator}
	checked := mem.Allocator{procedure = scrubbed, data = &state}
	testing.expect_value(t, project_pinned(to, "alpha", pin, record_projection, &other, checked), Error.None)
	testing.expect(t, other.calls == 1 && other.row.count == 2 && other.row.revision == 1)
	testing.expect_value(t, string(other.row.names[0].b[:other.row.names[0].n]), "A_NAME")
	testing.expect_value(t, string(other.row.names[1].b[:other.row.names[1].n]), "b_name")
	testing.expect(t, state.frees > 0 && state.dirty == 0 && state.live == 0)
	testing.expect_value(t, image_of(f), before)
	held := Contention{to = to}
	testing.expect_value(t, project_pinned(to, "alpha", pin, write_during_projection, &held), Error.None)
	testing.expect_value(t, held.why, Error.Busy)
	testing.expect_value(t, image_of(f), before)

	testing.expect_value(t, project(to, "missing", record_projection, &seen), Error.Not_Found)
	testing.expect_value(t, project(target(f, "other"), "alpha", record_projection, &seen), Error.Not_Found)
	testing.expect_value(t, project(target(f, "local", .Project), "alpha", record_projection, &seen), Error.Not_Found)
	expect(t, to, {verb = .Remove, identity = "alpha", expected = 1}, .None, 2)
	testing.expect_value(t, project(to, "alpha", record_projection, &seen), Error.Not_Found)
	testing.expect_value(t, seen.calls, 1)
}

// The caller of one execution transaction. It applies one fixed change and
// copies what the locked projection showed.
@(private = "file")
Keyed :: struct {
	change:    Change,
	selection: x.Selection,
	source:    string,
	history:   int,
	next:      u64,
}

@(private = "file")
keyed_visit :: proc(ctx: rawptr, p: ^Key_View) -> Change {
	k := (^Keyed)(ctx)
	k.selection, k.history, k.next = p.selection, len(p.history), p.next
	k.source = strings.clone(string(p.source), context.temp_allocator)
	return k.change
}

@(private = "file")
SELECTED :: "synthetic selected bytes"

@(private = "file")
select_change :: proc(revision: u64) -> Change {
	source := SELECTED
	return {effect = .Select, selection = {present = true, revision = revision}, source = transmute([]u8)source}
}

// SQLite stores user_version big endian at header offset 60.
@(private = "file")
format_of :: proc(f: Fixture) -> int {
	image := image_of(f)
	return int(image[63]) if len(image) >= 64 else 0
}

@(test)
version_one_images_upgrade_on_selection :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	put_version_one(t, f)
	k: Keyed
	testing.expect_value(t, execution_transact(to, "live", false, nil, &k, keyed_visit), Error.None)
	testing.expect(t, !k.selection.present && k.history == 0 && k.next == 1)
	testing.expect_value(t, format_of(f), 1)
	k.change = select_change(4)
	testing.expect_value(t, execution_transact(to, "live", true, nil, &k, keyed_visit), Error.None)
	testing.expect_value(t, format_of(f), 3)
	expect(t, to, {verb = .Show, identity = "gone"}, .Not_Found, 7)
	// An ordinary write keeps the selected bytes.
	expect(t, to, {verb = .Update, identity = "live", display_name = "Renamed", expected = 4}, .None, 5)
	testing.expect_value(t, format_of(f), 3)
	k = {}
	testing.expect_value(t, execution_transact(to, "live", false, nil, &k, keyed_visit), Error.None)
	testing.expect(t, k.selection.present && k.selection.revision == 4)
	testing.expect_value(t, k.source, SELECTED)
}

// A selection of no bytes or of more than a definition may hold is refused
// before the image is migrated or a statement is prepared. The close of each
// transaction succeeds, so every statement was finalized.
@(test)
selected_sources_are_bounded :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	put_version_one(t, f)
	bytes := make([]u8, MAX_DEFINITION + 1, context.temp_allocator)
	for &b, i in bytes { b = 'a' + u8(i % 26) }
	failed_closes = 0
	k: Keyed
	stored := 0
	for size, i in ([4]int{0, 1, MAX_DEFINITION, MAX_DEFINITION + 1}) {
		before := strings.clone(image_of(f), context.temp_allocator)
		k.change = {effect = .Select, selection = {present = true, revision = u64(i + 1)}, source = bytes[:size]}
		why := execution_transact(to, "live", true, nil, &k, keyed_visit)
		want := Error.None
		if size == 0 { want = .Invalid_Input }
		if size > MAX_DEFINITION { want = .Limit }
		testing.expect_value(t, why, want)
		if want == .None {
			stored = size
			testing.expect(t, image_of(f) != before)
		} else {
			testing.expect(t, image_of(f) == before, "a refused selection changed the image")
		}
		seen: Keyed
		testing.expect_value(t, execution_transact(to, "live", false, nil, &seen, keyed_visit), Error.None)
		testing.expect_value(t, len(seen.source), stored)
		testing.expect(t, seen.source == string(bytes[:stored]))
	}
	testing.expect_value(t, stored, MAX_DEFINITION)
	testing.expect_value(t, failed_closes, 0)
}

@(test)
execution_publication_faults_keep_a_complete_image :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	expect(t, to, create_op(f, "kept"), .None, 1)
	held := 0
	for cut in 1 ..= 6 {
		before := strings.clone(image_of(f), context.temp_allocator)
		k: Keyed
		testing.expect_value(t, execution_transact(to, "kept", false, nil, &k, keyed_visit), Error.None)
		k.change = {effect = .Reserve, record = {session = k.next, revision = 1, phase = .Starting}}
		publish_cut = cut
		why := execution_transact(to, "kept", true, nil, &k, keyed_visit)
		if cut <= 4 {
			testing.expect_value(t, why, Error.IO)
			testing.expect(t, image_of(f) == before)
		} else {
			// The reservation may be published, so a reopen must show it.
			testing.expect_value(t, why, Error.Indeterminate)
			held += 1
		}
		seen: Keyed
		testing.expect_value(t, execution_transact(to, "kept", false, nil, &seen, keyed_visit), Error.None)
		testing.expect_value(t, seen.history, held)
		testing.expect_value(t, seen.next, u64(held + 1))
	}
	testing.expect_value(t, publish_cut, 0)
}

// A valid defaultVariables patch of count names that start at first.
@(private = "file")
defaults_patch :: proc(t: ^testing.T, first, count: int, value: string) -> json.Value {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"defaultVariables":{`)
	for i in 0 ..< count {
		if i > 0 { strings.write_byte(&b, ',') }
		fmt.sbprintf(&b, `"k%d":"%s"`, first + i, value)
	}
	strings.write_string(&b, "}}")
	return patch_of(t, strings.to_string(b))
}

@(private = "file")
configured_update :: proc(patch: json.Value) -> Operation {
	return {verb = .Update, identity = "kept", keep_name = true, expectation = .Implicit, configuration = patch}
}

@(private = "file")
directory_patch :: proc(t: ^testing.T, path: string) -> json.Value {
	return patch_of(t, strings.concatenate({`{"workingDirectory":"`, path, `"}`}, context.temp_allocator))
}

@(test)
configuration_bounds_refuse_the_merged_document_unchanged :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	wide: [CONFIGURATION_STRING_BYTES]u8
	for &b in wide { b = 'a' }
	half := KEY_MAX / 2
	made := create_op(f, "kept")
	made.configuration = defaults_patch(t, 0, half, string(wide[:]))
	expect(t, to, made, .None, 1)
	before := strings.clone(image_of(f), context.temp_allocator)
	// Each patch is admissible. Only the merged document passes the byte bound.
	expect(t, to, configured_update(defaults_patch(t, half, half, string(wide[:]))), .Limit)
	testing.expect(t, image_of(f) == before)
	expect(t, to, configured_update(defaults_patch(t, half, half, "v")), .None, 2)
	before = strings.clone(image_of(f), context.temp_allocator)
	expect(t, to, configured_update(defaults_patch(t, KEY_MAX, 1, "v")), .Limit)
	testing.expect(t, image_of(f) == before)
}

@(test)
configuration_allocation_failures_return_no_partial_owner :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	made := create_op(f, "kept")
	made.configuration = defaults_patch(t, 0, 2, "v")
	expect(t, to, made, .None, 1)
	next := made
	next.identity = "next"
	ops := []Operation{{verb = .Show, identity = "kept"}, {verb = .List}, configured_update(defaults_patch(t, 2, 1, "v")), next}
	for op in ops {
		succeeded := false
		for budget in 0 ..< 200 {
			before := strings.clone(image_of(f), context.temp_allocator)
			state := Failing{backing = context.allocator, remaining = budget}
			r := execute(to, op, mem.Allocator{failing_proc, &state})
			why := r.error
			if why != .None {
				testing.expect(t, r.items == nil && r.keys == nil)
				testing.expect(t, image_of(f) == before)
			}
			result_release(&r)
			testing.expect_value(t, state.outstanding, 0)
			if why == .None {
				succeeded = true
				break
			}
		}
		testing.expect(t, succeeded)
	}
}

@(test)
configuration_publication_faults_keep_a_complete_image :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	expect(t, to, create_op(f, "kept"), .None, 1)
	// The first stored document also migrates the format.
	before := strings.clone(image_of(f), context.temp_allocator)
	publish_cut = 1
	expect(t, to, configured_update(directory_patch(t, "/first")), .IO)
	testing.expect(t, image_of(f) == before)
	testing.expect_value(t, format_of(f), 2)
	expect(t, to, configured_update(directory_patch(t, "/first")), .None, 2)
	revision: u64 = 2
	held := "/first"
	for format in ([]int{4, 5}) {
		if format == 5 {
			k := Keyed{change = select_change(1)}
			testing.expect_value(t, execution_transact(to, "kept", true, nil, &k, keyed_visit), Error.None)
		}
		testing.expect_value(t, format_of(f), format)
		for cut in 1 ..= 6 {
			before = strings.clone(image_of(f), context.temp_allocator)
			path := fmt.tprintf("/cut-%d-%d", format, cut)
			op := configured_update(directory_patch(t, path))
			publish_cut = cut
			why, _ := call(to, op)
			if cut <= 4 {
				testing.expect_value(t, why, Error.IO)
				testing.expect(t, image_of(f) == before)
			} else {
				testing.expect_value(t, why, Error.Indeterminate)
				revision += 1
				held = path
			}
			expect(t, to, {verb = .Show, identity = "kept"}, .None, revision)
			document, _ := document_of(f, "kept")
			testing.expect_value(t, document, strings.concatenate({`{"workingDirectory":"`, held, `"}`}, context.temp_allocator))
		}
	}
	testing.expect_value(t, publish_cut, 0)
}

@(test)
rebind_refuses_active_execution_and_keeps_history :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	allowed := "report"
	made := create_op(f, "kept")
	made.admit, made.admit_ctx = admit_named, &allowed
	expect(t, to, made, .None, 1)
	k := Keyed{change = select_change(1)}
	testing.expect_value(t, execution_transact(to, "kept", true, nil, &k, keyed_visit), Error.None)
	k.change = {effect = .Reserve, record = {session = 1, revision = 1, phase = .Starting}}
	testing.expect_value(t, execution_transact(to, "kept", true, nil, &k, keyed_visit), Error.None)

	allowed = "other"
	moved := Operation {
		verb = .Update, identity = "kept", keep_name = true, expectation = .Implicit,
		workflow = "other", has_workflow = true, admit = admit_named, admit_ctx = &allowed,
	}
	before := strings.clone(image_of(f), context.temp_allocator)
	expect(t, to, moved, .Busy)
	testing.expect(t, image_of(f) == before)

	// A patch that keeps the binding migrates the history image in place.
	expect(t, to, configured_update(directory_patch(t, "/kept")), .None, 2)
	testing.expect_value(t, format_of(f), 5)
	seen: Keyed
	testing.expect_value(t, execution_transact(to, "kept", false, nil, &seen, keyed_visit), Error.None)
	testing.expect(t, seen.selection.present && seen.history == 1 && seen.next == 2)

	k.change = {effect = .Update, record = {session = 1, revision = 1, phase = .Completed}}
	testing.expect_value(t, execution_transact(to, "kept", true, nil, &k, keyed_visit), Error.None)
	expect(t, to, moved, .None, 3)
	seen = {}
	testing.expect_value(t, execution_transact(to, "kept", false, nil, &seen, keyed_visit), Error.None)
	testing.expect(t, !seen.selection.present && seen.history == 1 && seen.next == 2)
	document, _ := document_of(f, "kept")
	testing.expect_value(t, document, `{"workingDirectory":"/kept"}`)
}

@(test)
execution_allocation_failures_publish_nothing :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	expect(t, to, create_op(f, "kept"), .None, 1)
	k := Keyed{change = select_change(1)}
	testing.expect_value(t, execution_transact(to, "kept", true, nil, &k, keyed_visit), Error.None)
	k.change = {effect = .Reserve, record = {session = 1, revision = 1, phase = .Starting}}
	testing.expect_value(t, execution_transact(to, "kept", true, nil, &k, keyed_visit), Error.None)
	succeeded := false
	for budget in 0 ..< 200 {
		before := strings.clone(image_of(f), context.temp_allocator)
		next := Keyed{change = {effect = .Reserve, record = {session = 2, revision = 1, phase = .Starting}}}
		state := Failing{backing = context.allocator, remaining = budget}
		why := execution_transact(to, "kept", true, nil, &next, keyed_visit, mem.Allocator{failing_proc, &state})
		testing.expect_value(t, state.outstanding, 0)
		if why == .None {
			succeeded = true
			break
		}
		testing.expect(t, image_of(f) == before)
	}
	testing.expect(t, succeeded)
}

@(private = "file")
AGENT_PLAN :: `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}`

@(test)
agent_definitions_are_admitted_without_dependencies :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	put_file(t, f.definition, AGENT_PLAN)
	expect(t, to, create_op(f, "agent"), .None, 1)
	reviewer := `{"format":"noko-plan-1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"},{"id":"a","kind":"agent","role":"reviewer"}],"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}`
	put_file(t, f.definition, reviewer)
	expect(t, to, create_op(f, "reviewer"), .Definition_Denied)
}

@(private = "file")
Seen_Configuration :: struct {
	text: [512]u8,
	n:    int,
	live: bool,
}

@(private = "file")
see_configuration :: proc(ctx: rawptr, p: ^Key_View) -> Change {
	seen := (^Seen_Configuration)(ctx)
	seen.live = p.live
	seen.n = copy(seen.text[:], p.configuration)
	return {}
}

@(test)
key_view_carries_the_configuration :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	allowed := "report"
	expect(t, to, {verb = .Create, identity = "alpha", workflow = "report", keep_name = true,
		expectation = .Implicit, admit = admit_named, admit_ctx = &allowed}, .None, 1)
	seen: Seen_Configuration
	testing.expect_value(t, execution_transact(to, "alpha", false, nil, &seen, see_configuration), Error.None)
	// A version 2 image has no documents.
	testing.expect(t, seen.live && seen.n == 0)
	expect(t, to, {verb = .Update, identity = "alpha", keep_name = true, expectation = .Implicit,
		admit = admit_named, admit_ctx = &allowed, configuration = patch_of(t, `{"nodePatches":{"a":{"model":"m"}}}`)}, .None, 2)
	testing.expect_value(t, execution_transact(to, "alpha", false, nil, &seen, see_configuration), Error.None)
	testing.expect_value(t, string(seen.text[:seen.n]), `{"nodePatches":{"a":{"model":"m"}}}`)
}

// What one locked view of a key showed.
@(private = "file")
Listed :: struct {
	change:         Change,
	rows, reserved: int,
	retired:        int,
	oldest, newest: u64,
	next:           u64,
}

@(private = "file")
listed_visit :: proc(ctx: rawptr, p: ^Key_View) -> Change {
	l := (^Listed)(ctx)
	l.rows, l.reserved, l.retired, l.oldest, l.newest, l.next = len(p.history), 0, 0, 0, 0, p.next
	for item in p.history {
		if x.active(item.record.phase) { l.reserved += 1 }
		if item.retired { l.retired += 1 }
		if l.oldest == 0 { l.oldest = item.record.session }
		l.newest = item.record.session
	}
	return l.change
}

@(private = "file")
SEEDED :: 4096

// A valid image of an older build: SEEDED completed runs of one key.
@(private = "file")
seed_settled :: proc(t: ^testing.T, f: Fixture, identity: string) {
	dir, device, why := open_root(f.root)
	if !testing.expect_value(t, why, Error.None) { return }
	defer close_fd(dir)
	image, read_why := read_image(dir, device, context.temp_allocator)
	testing.expect_value(t, read_why, Error.None)
	db, version, load_why := db_from_image(image)
	if !testing.expect_value(t, load_why, Error.None) { return }
	defer sqlite3_close(db)
	testing.expect_value(t, version, 3)
	profile, _ := text_make("local")
	key, _ := text_make(identity)
	testing.expect(t, db_exec(db, "BEGIN"))
	for session in 1 ..= SEEDED {
		stmt, ok := db_keyed(db, "INSERT INTO executions(profile,scope,identity,session,retired,revision,workflow_revision,plan_instance,phase,reason) VALUES(?1,?2,?3,?4,0,1,zeroblob(32),zeroblob(32),3,'')", &profile, .User, &key)
		if !testing.expect(t, ok) { return }
		inserted := sqlite3_bind_int64(stmt, 4, i64(session)) == SQLITE_OK && sqlite3_step(stmt) == SQLITE_DONE
		_ = sqlite3_finalize(stmt)
		if !testing.expect(t, inserted) { return }
	}
	testing.expect(t, db_exec(db, "UPDATE sessions SET last=4096 WHERE id=1"))
	testing.expect(t, db_exec(db, "COMMIT"))
	testing.expect_value(t, publish_db(dir, db), Error.None)
}

@(test)
execution_history_is_compacted_to_the_listed_rows :: proc(t: ^testing.T) {
	f := fixture(t)
	to := target(f)
	expect(t, to, create_op(f, "kept"), .None, 1)
	k := Keyed{change = select_change(1)}
	testing.expect_value(t, execution_transact(to, "kept", true, nil, &k, keyed_visit), Error.None)
	seed_settled(t, f, "kept")
	seen: Listed
	testing.expect_value(t, execution_transact(to, "kept", false, nil, &seen, listed_visit), Error.None)
	testing.expect(t, seen.rows == SEEDED && seen.next == 4097)

	write :: proc(t: ^testing.T, to: Target, effect: x.Effect, session: u64, phase: x.Phase, revision: u64 = 1) -> Error {
		l := Listed{change = {effect = effect, record = {session = session, revision = revision, phase = phase}}}
		return execution_transact(to, "kept", true, nil, &l, listed_visit)
	}
	view :: proc(t: ^testing.T, to: Target) -> (l: Listed) {
		testing.expect_value(t, execution_transact(to, "kept", false, nil, &l, listed_visit), Error.None)
		return
	}

	// A failed publication keeps every row.
	before := strings.clone(image_of(f), context.temp_allocator)
	publish_cut = 1
	testing.expect_value(t, write(t, to, .Reserve, 4097, .Starting), Error.IO)
	testing.expect(t, image_of(f) == before)

	testing.expect_value(t, write(t, to, .Reserve, 4097, .Starting), Error.None)
	seen = view(t, to)
	testing.expect(t, seen.rows == 101 && seen.reserved == 1 && seen.oldest == 3997 && seen.newest == 4097)
	// A launch that never happened keeps the last listed row.
	testing.expect_value(t, write(t, to, .Release, 4097, .Starting), Error.None)
	seen = view(t, to)
	testing.expect(t, seen.rows == 100 && seen.oldest == 3997 && seen.newest == 4096 && seen.next == 4098)
	// Settling a run pushes the oldest one out.
	testing.expect_value(t, write(t, to, .Reserve, 4098, .Starting), Error.None)
	testing.expect_value(t, write(t, to, .Update, 4098, .Completed), Error.None)
	seen = view(t, to)
	testing.expect(t, seen.rows == 100 && seen.reserved == 0 && seen.oldest == 3998 && seen.newest == 4098)

	// A reservation survives removal and recreation until its owner settles it.
	testing.expect_value(t, write(t, to, .Reserve, 4099, .Starting), Error.None)
	expect(t, to, {verb = .Remove, identity = "kept", expected = 1}, .None, 2)
	expect(t, to, create_op(f, "kept", 2), .None, 3)
	k = {change = select_change(3)}
	testing.expect_value(t, execution_transact(to, "kept", true, nil, &k, keyed_visit), Error.None)
	seen = view(t, to)
	testing.expect(t, seen.rows == 1 && seen.reserved == 1 && seen.retired == 1 && seen.newest == 4099)
	testing.expect_value(t, write(t, to, .Update, 4099, .Cancelled), Error.None)
	seen = view(t, to)
	testing.expect(t, seen.rows == 0 && seen.next == 4100, "a pruned session id was reused or kept")

	// The same old image admits the next run after a recreation.
	other := fixture(t)
	then := target(other)
	expect(t, then, create_op(other, "kept"), .None, 1)
	k = {change = select_change(1)}
	testing.expect_value(t, execution_transact(then, "kept", true, nil, &k, keyed_visit), Error.None)
	seed_settled(t, other, "kept")
	expect(t, then, {verb = .Remove, identity = "kept", expected = 1}, .None, 2)
	expect(t, then, create_op(other, "kept", 2), .None, 3)
	testing.expect_value(t, write(t, then, .Reserve, 4097, .Starting, 3), Error.None)
	seen = view(t, then)
	testing.expect(t, seen.rows == 1 && seen.retired == 0 && seen.oldest == 4097)
}

// Admit the next session of one key and leave it in phase.
@(private = "file")
add_run :: proc(t: ^testing.T, to: Target, identity: string, phase: x.Phase) {
	seen: Keyed
	testing.expect_value(t, execution_transact(to, identity, false, nil, &seen, keyed_visit), Error.None)
	seen.change = {effect = .Reserve, record = {session = seen.next, revision = 1, phase = .Starting}}
	testing.expect_value(t, execution_transact(to, identity, true, nil, &seen, keyed_visit), Error.None)
	if phase == .Starting { return }
	seen.change = {effect = .Update, record = {session = seen.change.record.session, revision = 1, phase = phase}}
	testing.expect_value(t, execution_transact(to, identity, true, nil, &seen, keyed_visit), Error.None)
}

// The replacement published by the view's after-read or image-open callback.
@(private = "file", thread_local)
swap_path: string
@(private = "file", thread_local)
swap_bytes: string
@(private = "file", thread_local)
swap_test: ^testing.T

@(private = "file")
swap_image :: proc() {
	put_file(swap_test, swap_path, swap_bytes)
}

@(private = "file")
expect_close_attempts :: proc(t: ^testing.T, observed: Read_Close_Test, count: int, loc := #caller_location) {
	testing.expect_value(t, observed.attempts, count, loc = loc)
	testing.expect_value(t, observed.successes, count, loc = loc)
}

@(private = "file")
mark_view_after_read :: proc() {
	view_after_read = nil
}

@(private = "file")
Close_Fault :: enum {Image, Root}

@(private = "file")
observe_view_close :: proc(
	t: ^testing.T, f: Fixture, want: View_Want, pin: ^Root_Pin,
	faults: bit_set[Close_Fault], images, roots: int, why: Error,
	reached_after_read := false, after_open: proc() = nil, profile := "local",
	allocator := context.allocator, loc := #caller_location,
) -> View {
	image := Read_Close_Test{force_failure = .Image in faults}
	root := Read_Close_Test{force_failure = .Root in faults}
	// lifetime: both observations are borrowed during this call and cleared before return.
	image_close_test, view_root_close_test = &image, &root
	image_after_open, view_after_read = after_open, mark_view_after_read
	defer {
		image_close_test, view_root_close_test = nil, nil
		image_after_open, view_after_read = nil, nil
	}
	v := read_view(f.root, profile, want, pin, allocator)
	expect_close_attempts(t, image, images, loc)
	expect_close_attempts(t, root, roots, loc)
	testing.expect(t, image_after_open == nil, loc = loc)
	testing.expect_value(t, view_after_read == nil, reached_after_read, loc = loc)
	testing.expect_value(t, v.error, why, loc = loc)
	if why != .None {
		testing.expect(t, v.items == nil && v.history == nil && !v.found && v.selected == 0, loc = loc)
		testing.expect(t, v.environment == (Env{}) && v.keys == (Item_Keys{}), loc = loc)
		testing.expect(t, v.allocator.procedure == allocator.procedure && v.allocator.data == allocator.data, loc = loc)
	}
	return v
}

// The fixture store starts empty and only a committed image may appear.
@(private = "file")
expect_store_contents :: proc(t: ^testing.T, f: Fixture, has_image: bool, loc := #caller_location) {
	dir := posix.opendir(cpath(f.root))
	if !testing.expect(t, dir != nil, loc = loc) { return }
	images := 0
	for {
		posix.set_errno(.NONE)
		entry := posix.readdir(dir)
		if entry == nil {
			testing.expect(t, posix.errno() == .NONE, loc = loc)
			break
		}
		name := string(cstring(&entry.d_name[0]))
		if name == "." || name == ".." { continue }
		testing.expect_value(t, name, IMAGE_NAME, loc = loc)
		images += 1
	}
	testing.expect(t, posix.closedir(dir) == .OK, loc = loc)
	testing.expect_value(t, images, 1 if has_image else 0, loc = loc)
}

@(private = "file")
view_close_on_empty_store :: proc(t: ^testing.T, f: Fixture, want: View_Want) {
	pin: Root_Pin
	invalid := observe_view_close(t, f, want, &pin, {.Image, .Root}, 0, 0, .Invalid_Input, profile = "")
	testing.expect(t, pin == (Root_Pin{}))
	view_release(&invalid)

	failed := observe_view_close(t, f, want, &pin, {.Root}, 0, 1, .IO, reached_after_read = true)
	view_release(&failed)
	captured, why := root_identity(f.root)
	testing.expect(t, why == .None && pin == captured && pin.inode != 0)
	expect_store_contents(t, f, false)
	empty := read_view(f.root, "local", want, &pin)
	testing.expect(t, empty.error == .None && empty.items == nil && !empty.found)
	view_release(&empty)
}

// One generation: both names and the run count belong to the same image.
@(private = "file")
expect_generation :: proc(t: ^testing.T, v: View, name: string, runs: int, loc := #caller_location) {
	v := v
	testing.expect_value(t, v.error, Error.None, loc = loc)
	if !testing.expect_value(t, len(v.items), 2, loc = loc) { return }
	testing.expect_value(t, text_string(&v.items[0].identity), "alpha", loc = loc)
	testing.expect_value(t, v.items[0].scope, Scope.User, loc = loc)
	testing.expect_value(t, text_string(&v.items[1].identity), "beta", loc = loc)
	testing.expect_value(t, v.items[1].scope, Scope.Project, loc = loc)
	for &item in v.items {
		testing.expect_value(t, text_string(&item.display_name), name, loc = loc)
		testing.expect_value(t, int(item.env.used), 0, loc = loc)
	}
	testing.expect(t, v.found && v.selected == 0, loc = loc)
	if !testing.expect_value(t, len(v.history), runs, loc = loc) { return }
	testing.expect(t, v.history[0].record.session == 1 && v.history[0].record.phase == .Completed, loc = loc)
	if runs == 2 {
		testing.expect(t, v.history[1].record.session == 2 && v.history[1].record.phase == .Starting, loc = loc)
	}
}

@(private = "file")
expect_view_detail :: proc(t: ^testing.T, v: ^View) {
	at := 0
	name, more := d.env_next(&v.environment, &at)
	testing.expect(t, more && name.name == "TOKEN" && name.value == "")
	_, extra := d.env_next(&v.environment, &at)
	testing.expect(t, !extra)
	testing.expect(t, v.keys.defaults.count == 1 && key_name(&v.keys.defaults, 0) == "a")
	testing.expect(t, v.keys.patches.count == 1 && key_name(&v.keys.patches, 0) == "n")
}

@(private = "file")
view_close_on_populated_store :: proc(t: ^testing.T, f: Fixture, want: View_Want, first: string) {
	for faults in ([?]bit_set[Close_Fault]{{.Image}, {.Root}, {.Image, .Root}}) {
		pin: Root_Pin
		state := Scrubbed{backing = context.allocator}
		allocator := context.allocator
		check_wipe := .Image in faults && .Root not_in faults
		if check_wipe { allocator = {scrubbed, &state} }
		failed := observe_view_close(t, f, want, &pin, faults, 1, 1, .IO,
			reached_after_read = .Image not_in faults, allocator = allocator)
		view_release(&failed)
		if check_wipe {
			testing.expect(t, state.frees == 1 && state.dirty == 0 && state.live == 0)
			testing.expect_value(t, state.last_free_size, len(first))
		}
		testing.expect(t, pin.inode != 0)
		testing.expect_value(t, image_of(f), first)
		expect_store_contents(t, f, true)
		reopened := read_view(f.root, "local", want, &pin)
		expect_generation(t, reopened, "first", 1)
		expect_view_detail(t, &reopened)
		view_release(&reopened)
	}
}

@(private = "file")
view_close_on_unlinked_image :: proc(t: ^testing.T, f: Fixture, want: View_Want, first, second: string) {
	swap_bytes = second
	defer swap_bytes = ""
	for fail_close in ([2]bool{true, false}) {
		put_file(t, swap_path, first)
		view_reads = 0
		pin: Root_Pin
		if fail_close {
			failed := observe_view_close(t, f, want, &pin, {.Image}, 1, 1, .IO, after_open = swap_image)
			view_release(&failed)
		} else {
			retried := observe_view_close(t, f, want, &pin, {}, 2, 1, .None,
				reached_after_read = true, after_open = swap_image)
			expect_generation(t, retried, "second", 2)
			expect_view_detail(t, &retried)
			view_release(&retried)
		}
		testing.expect_value(t, view_reads, 1)
		testing.expect_value(t, image_of(f), second)
		expect_store_contents(t, f, true)
	}
}

@(private = "file")
view_close_preserves_earlier_errors :: proc(t: ^testing.T, f: Fixture, want: View_Want, first: string) {
	put_file(t, swap_path, first, 0o644)
	unsafe := observe_view_close(t, f, want, nil, {.Image, .Root}, 1, 1, .Unsafe)
	view_release(&unsafe)
	put_file(t, swap_path, "")
	empty := observe_view_close(t, f, want, nil, {.Image, .Root}, 1, 1, .Corrupt)
	view_release(&empty)
	put_file(t, swap_path, "malformed")
	bad_db := observe_view_close(t, f, want, nil, {.Root}, 1, 1, .Corrupt, reached_after_read = true)
	view_release(&bad_db)

	put_file(t, swap_path, first)
	state := Failing{backing = context.allocator, remaining = 0}
	exhausted := observe_view_close(t, f, want, nil, {.Image, .Root}, 1, 1, .Resource,
		allocator = mem.Allocator{failing_proc, &state})
	view_release(&exhausted)
	testing.expect_value(t, state.outstanding, 0)
	testing.expect_value(t, image_of(f), first)
	expect_store_contents(t, f, true)
}

@(private = "file")
count_close_admission :: proc(ctx: rawptr, workflow: string, scope: Workflow_Scope) -> (Binding, Error) {
	calls := (^int)(ctx)
	calls^ += 1
	allowed := "report"
	return admit_named(&allowed, workflow, scope)
}

@(private = "file")
image_close_stops_locked_callers :: proc(t: ^testing.T, f: Fixture, pin: Root_Pin) {
	user := target(f)
	before := strings.clone(image_of(f), context.temp_allocator)
	image := Read_Close_Test{force_failure = true}
	defer image_close_test = nil

	seen: Seen
	// lifetime: image belongs to this frame and is borrowed during each operation.
	image_close_test = &image
	why := project_pinned(user, "alpha", pin, record_projection, &seen)
	image_close_test = nil
	expect_close_attempts(t, image, 1)
	testing.expect_value(t, why, Error.IO)
	testing.expect_value(t, seen.calls, 0)
	testing.expect_value(t, image_of(f), before)
	testing.expect_value(t, project_pinned(user, "alpha", pin, record_projection, &seen), Error.None)
	testing.expect_value(t, seen.calls, 1)

	k := Keyed{change = select_change(2)}
	image = {force_failure = true}
	image_close_test = &image
	why = execution_transact(user, "alpha", true, nil, &k, keyed_visit)
	image_close_test = nil
	expect_close_attempts(t, image, 1)
	testing.expect_value(t, why, Error.IO)
	// A visit to this fixture reports the next session.
	testing.expect(t, k.next == 0 && k.source == "" && k.history == 0 && !k.selection.present)
	testing.expect_value(t, image_of(f), before)

	admissions := 0
	op := create_op(f, "close-recovery")
	op.admit, op.admit_ctx = count_close_admission, &admissions
	image = {force_failure = true}
	image_close_test = &image
	r := execute(user, op)
	image_close_test = nil
	expect_close_attempts(t, image, 1)
	testing.expect_value(t, r.error, Error.IO)
	testing.expect(t, r.items == nil && r.keys == nil && !r.has_more && !r.removed &&
		r.identity == (Text{}) && r.revision == 0)
	result_release(&r)
	testing.expect_value(t, admissions, 0)
	testing.expect_value(t, image_of(f), before)
	expect_store_contents(t, f, true)

	testing.expect_value(t, execution_transact(user, "alpha", true, nil, &k, keyed_visit), Error.None)
	testing.expect(t, k.next != 0)
	expect(t, user, op, .None, 1)
	testing.expect_value(t, admissions, 1)
}

@(test)
a_view_is_one_coherent_image :: proc(t: ^testing.T) {
	f := fixture(t)
	user, project_side := target(f), target(f, "local", .Project)
	want := View_Want{set = true, scope = .User, identity = "alpha"}

	empty := read_view(f.root, "local", want, nil)
	testing.expect(t, empty.error == .None && empty.items == nil && !empty.found)
	view_release(&empty)
	view_close_on_empty_store(t, f, want)

	create := create_op(f, "alpha")
	create.display_name = "first"
	create.env = []Env_Var{{"TOKEN", "synthetic-private-value"}}
	create.configuration = patch_of(t, `{"defaultVariables":{"a":1},"nodePatches":{"n":{"model":"m"}}}`)
	expect(t, user, create, .None, 1)
	other_scope := create_op(f, "beta")
	other_scope.display_name = "first"
	expect(t, project_side, other_scope, .None, 1)
	expect(t, target(f, "other"), create_op(f, "hidden"), .None, 1)
	k := Keyed{change = select_change(1)}
	testing.expect_value(t, execution_transact(user, "alpha", true, nil, &k, keyed_visit), Error.None)
	add_run(t, user, "alpha", .Completed)
	first := strings.clone(image_of(f), context.temp_allocator)
	expect(t, user, {verb = .Update, identity = "alpha", display_name = "second", expected = 1}, .None, 2)
	expect(t, project_side, {verb = .Update, identity = "beta", display_name = "second", expected = 1}, .None, 2)
	add_run(t, user, "alpha", .Starting)
	second := strings.clone(image_of(f), context.temp_allocator)

	swap_test = t
	swap_path = fmt.tprintf("%s/%s", f.root, IMAGE_NAME)
	defer {
		swap_test = nil
		swap_path, swap_bytes = "", ""
	}
	view_close_on_unlinked_image(t, f, want, first, second)
	view_close_preserves_earlier_errors(t, f, want, first)
	view_close_on_populated_store(t, f, want, first)
	put_file(t, swap_path, first)
	view_after_read = swap_image
	defer view_after_read = nil
	pin: Root_Pin
	// Each view is overtaken by the other generation once it holds its image.
	for generation, i in ([3]int{1, 2, 1}) {
		swap_bytes = second if generation == 1 else first
		view_reads = 0
		v := read_view(f.root, "local", want, &pin)
		testing.expect_value(t, view_reads, 1)
		expect_generation(t, v, "first" if generation == 1 else "second", generation)
		if i == 0 {
			expect_view_detail(t, &v)
		}
		view_release(&v)
	}
	view_after_read = nil
	testing.expect(t, pin.inode != 0)

	// An identical directory at the same path is another store.
	kept := fmt.tprintf("%s.original", f.root)
	testing.expect(t, posix.rename(cpath(f.root), cpath(kept)) == 0)
	testing.expect(t, posix.mkdir(cpath(f.root), transmute(posix.mode_t)u16(0o700)) == .OK)
	put_file(t, swap_path, second)
	view_reads = 0
	expected_pin := pin
	refused := observe_view_close(t, f, want, &pin, {.Root}, 0, 1, .Unsafe)
	testing.expect(t, refused.error == .Unsafe && refused.items == nil && refused.history == nil)
	testing.expect_value(t, view_reads, 0)
	testing.expect(t, pin == expected_pin)
	view_release(&refused)
	testing.expect(t, posix.unlink(cpath(swap_path)) == .OK)
	testing.expect(t, posix.rmdir(cpath(f.root)) == .OK)
	testing.expect(t, posix.rename(cpath(kept), cpath(f.root)) == 0)
	restored := read_view(f.root, "local", want, &pin)
	// The last view above was overtaken by the second generation.
	expect_generation(t, restored, "second", 2)
	view_release(&restored)

	// Another scope, another profile and a removed key have no detail.
	expect(t, user, create_op(f, "gone"), .None, 1)
	expect(t, user, {verb = .Remove, identity = "gone", expected = 1}, .None, 2)
	for absent in ([]View_Want{{true, .Project, "alpha"}, {true, .User, "hidden"}, {true, .User, "gone"}, {}}) {
		v := read_view(f.root, "local", absent, &pin)
		testing.expect_value(t, v.error, Error.None)
		testing.expect_value(t, len(v.items), 2)
		testing.expect(t, !v.found && v.history == nil && v.environment.used == 0 && v.keys.defaults.count == 0)
		view_release(&v)
	}

	// A run admitted before a removal stays with its reservation, not the view.
	expect(t, user, create_op(f, "gamma"), .None, 1)
	k = {change = select_change(1)}
	testing.expect_value(t, execution_transact(user, "gamma", true, nil, &k, keyed_visit), Error.None)
	add_run(t, user, "gamma", .Starting)
	expect(t, user, {verb = .Remove, identity = "gamma", expected = 1}, .None, 2)
	expect(t, user, create_op(f, "gamma", 2), .None, 3)
	reborn := read_view(f.root, "local", {true, .User, "gamma"}, &pin)
	testing.expect(t, reborn.error == .None && reborn.found && reborn.history == nil)
	view_release(&reborn)

	succeeded := false
	for budget in 0 ..< 200 {
		state := Failing{backing = context.allocator, remaining = budget}
		v := read_view(f.root, "local", want, &pin, mem.Allocator{failing_proc, &state})
		why := v.error
		if why != .None {
			testing.expect_value(t, why, Error.Resource)
			testing.expect(t, v.items == nil && v.history == nil && !v.found && v.environment.used == 0)
		}
		view_release(&v)
		testing.expect_value(t, state.outstanding, 0)
		if why == .None {
			succeeded = true
			break
		}
	}
	testing.expect(t, succeeded)

	image_close_stops_locked_callers(t, f, pin)
}
