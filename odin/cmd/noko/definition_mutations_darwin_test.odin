#+test
#+build darwin
package main

// The public definition contract over a real private Hako SQLite store.

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import catalog "../../catalog"
import dg "../../definitiongraphql"

@(private = "file")
SOURCE :: `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"first"},{"id":"m","kind":"literal","text":"same"}],"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"m"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}`

@(private = "file")
Fixture :: struct {
	path:  [1024]u8,
	dir:   string,
	fd:    i32,
	root:  catalog.Verified_Root,
	arena: virtual.Arena,
}

@(private = "file")
open_fixture :: proc(t: ^testing.T, f: ^Fixture) -> bool {
	temporary := os.get_env("TMPDIR", context.temp_allocator)
	if len(temporary) == 0 {return false}
	n := copy(f.path[:], temporary)
	n += copy(f.path[n:], "/definition-public.XXXXXX")
	if posix.mkdtemp(raw_data(f.path[:])) == nil {return false}
	f.dir = string(f.path[:n])
	f.fd = i32(posix.open(cstring(raw_data(f.path[:])), {}))
	info: posix.stat_t
	if f.fd < 0 || posix.fstat(posix.FD(f.fd), &info) != .OK {return false}
	f.root = {store_fd = f.fd, config_fd = f.fd, device = u64(info.st_dev), inode = u64(info.st_ino), config_device = u64(info.st_dev), config_inode = u64(info.st_ino)}
	owner, err := catalog.open(f.root, .Init, context.allocator)
	if err != .None || catalog.close(&owner) != .None {return false}
	testing.expect(t, virtual.arena_init_growing(&f.arena) == nil)
	path := strings.concatenate({f.dir, "/source.json"}, context.temp_allocator)
	return os.write_entire_file(path, transmute([]u8)string(SOURCE)) == nil
}

@(private = "file")
close_fixture :: proc(f: ^Fixture) {
	virtual.arena_destroy(&f.arena)
	_ = posix.close(posix.FD(f.fd))
	_ = os.remove_all(f.dir)
}

@(private = "file")
ask :: proc(f: ^Fixture, host: ^Definition_Host, query: string) -> string {
	a := virtual.arena_allocator(&f.arena)
	quoted := dg.json_write({kind = .String, text = query}, a)
	body := strings.concatenate({`{"query":`, quoted, `}`}, a)
	response, _ := dg.execute(&host.api, dg.principal(&host.api), transmute([]u8)body, a)
	return string(response.body)
}

@(private = "file")
has :: proc(t: ^testing.T, body, want: string, loc := #caller_location) {
	testing.expectf(t, strings.contains(body, want), "missing %q in %.600s", want, body, loc = loc)
}

@(test)
definition_public_catalog_lifecycle :: proc(t: ^testing.T) {
	f := new(Fixture)
	defer free(f)
	if !open_fixture(t, f) {
		testing.expect(t, false, "cannot create the private fixture")
		return
	}
	defer close_fixture(f)
	caller := catalog.Caller{principal = "local", read = true, source = true, author = true}
	host := new(Definition_Host)
	defer free(host)
	definition_host_init(host, f.root, caller, true, context.allocator)
	defer definition_host_destroy(host)
	testing.expect(t, definition_host_bind(host, f.fd, "demo=source.json"))

	has(t, ask(f, host, `{ workflowDefinition(workflowName: "demo") { versionId } }`), `"workflowDefinition":null`)
	IMPORT :: `mutation { importWorkflowDefinition(input: {workflowName: "demo"}) { outcome version { versionId revision } } }`
	has(t, ask(f, host, IMPORT), `"outcome":"seeded","version":{"versionId":"1","revision":1}`)
	has(t, ask(f, host, IMPORT), `"outcome":"unchanged"`)
	PROMPT :: `mutation { updateWorkflowDefinitionPrompt(input: {workflowName: "demo", expectedVersionId: "1", expectedRevision: 1, requestId: "00000000000000000000000000000001", nodeId: "n", field: "prompt", text: "second"}) { version { versionId revision } } }`
	has(t, ask(f, host, PROMPT), `"versionId":"2","revision":2`)
	has(t, ask(f, host, PROMPT), `"versionId":"2","revision":2`)
	has(t, ask(f, host, `mutation { undoWorkflowDefinition(input: {workflowName: "demo", expectedVersionId: "2", expectedRevision: 2}) { version { versionId revision } } }`), `"versionId":"1","revision":3`)
	has(t, ask(f, host, `mutation { redoWorkflowDefinition(input: {workflowName: "demo", expectedVersionId: "1", expectedRevision: 3}) { version { versionId revision } } }`), `"versionId":"2","revision":4`)
	has(t, ask(f, host, `{ workflowDefinition(workflowName: "demo", versionId: "1") { versionId revision } }`), `"versionId":"1","revision":4`)
	has(t, ask(f, host, `{ workflowDefinitionDiff(workflowName: "demo", againstFile: true) { path } }`), `"path":"/nodes"`)
	has(t, ask(f, host, `mutation { restoreWorkflowDefinition(input: {workflowName: "demo", expectedVersionId: "2", expectedRevision: 4, versionId: "1"}) { version { versionId revision } } }`), `"versionId":"5","revision":5`)

	PATCH :: `mutation { updateWorkflowDefinition(input: {workflowName: "demo", expectedVersionId: "5", expectedRevision: 5, requestId: "00000000000000000000000000000002", patchJson: "[{\"op\":\"replace\",\"path\":\"/nodes/0/text\",\"value\":\"patched\"}]"}) { version { versionId revision documentJson } } }`
	patched := ask(f, host, PATCH)
	has(t, patched, `"versionId":"6","revision":6`)
	testing.expect_value(t, ask(f, host, PATCH), patched)
	// The patch starts a new branch, so there is nothing to undo.
	has(t, ask(f, host, `mutation { undoWorkflowDefinition(input: {workflowName: "demo", expectedVersionId: "6", expectedRevision: 6}) { version { revision } } }`), "definition_conflict_or_invalid")
	HISTORY :: `{ workflowDefinitionHistory(workflowName: "demo") { versionId operation actor createdAt retained } }`
	// Seed, prompt, undo, redo, restore and patch each recorded one event. The
	// patch starts the only live branch.
	FACTS :: `{ workflowDefinitionHistory(workflowName: "demo") { versionId operation actor retained } }`
	has(t, ask(f, host, FACTS), `"data":{"workflowDefinitionHistory":[{"versionId":"6","operation":"edit","actor":"graphql","retained":true},{"versionId":"5","operation":"restore","actor":"graphql","retained":false},{"versionId":"2","operation":"redo","actor":"graphql","retained":false},{"versionId":"1","operation":"undo","actor":"graphql","retained":false},{"versionId":"2","operation":"edit","actor":"graphql","retained":false},{"versionId":"1","operation":"seed","actor":"graphql","retained":false}]}`)
	stamped := ask(f, host, HISTORY)
	testing.expect_value(t, strings.count(stamped, `"createdAt":"2`), 6)
	testing.expect_value(t, strings.count(stamped, `Z","retained"`), 6)
	has(t, ask(f, host, `mutation { importWorkflowDefinition(input: {workflowName: "demo", historyRetention: 0}) { outcome } }`), "definition_unavailable")
	has(t, ask(f, host, `mutation { exportWorkflowDefinition(input: {workflowName: "demo", writeToSource: true}) { wroteToSource } }`), `"wroteToSource":true`)
	path := strings.concatenate({f.dir, "/source.json"}, context.temp_allocator)
	stored, read_err := os.read_entire_file_from_path(path, context.temp_allocator)
	testing.expect(t, read_err == nil && strings.contains(string(stored), `"text":"patched"`), fmt.tprint(string(stored)))
	has(t, ask(f, host, IMPORT), `"outcome":"unchanged","version":{"versionId":"6","revision":6}`)

	// A genuinely damaged event label makes the same query unavailable.
	database := strings.concatenate({f.dir, "/catalog.sqlite"}, context.temp_allocator)
	healthy, database_err := os.read_entire_file_from_path(database, context.temp_allocator)
	if !testing.expect(t, database_err == nil) {return}
	damaged, changed := strings.replace_all(string(healthy), "graphql", "graph\x01l", context.temp_allocator)
	testing.expect(t, changed)
	testing.expect(t, os.write_entire_file(database, transmute([]u8)damaged) == nil)
	has(t, ask(f, host, HISTORY), "definition_unavailable")
}

@(private = "file")
redact_audit :: proc(_: rawptr, _: dg.Principal, _, _: string, _: mem.Allocator) -> (string, string, bool) {
	return "hidden-actor", "hidden-reason", true
}

// Refuses only the older row, after the newer row was already projected.
@(private = "file")
refuse_older_audit :: proc(_: rawptr, _: dg.Principal, actor, reason: string, _: mem.Allocator) -> (string, string, bool) {
	return actor, reason, reason != "private-older"
}

@(test)
definition_public_history_projects_every_row :: proc(t: ^testing.T) {
	f := new(Fixture)
	defer free(f)
	if !open_fixture(t, f) {
		testing.expect(t, false, "cannot create the private fixture")
		return
	}
	defer close_fixture(f)
	host := new(Definition_Host)
	defer free(host)
	definition_host_init(host, f.root, {principal = "local", read = true, source = true, author = true}, false, context.allocator)
	defer definition_host_destroy(host)
	testing.expect(t, definition_host_bind(host, f.fd, "demo=source.json"))
	HISTORY :: `{ workflowDefinitionHistory(workflowName: "demo") { auditId actor reason } }`
	IDS :: `{ workflowDefinitionHistory(workflowName: "demo") { auditId } }`

	has(t, ask(f, host, `mutation { importWorkflowDefinition(input: {workflowName: "demo"}) { outcome } }`), `"outcome":"seeded"`)
	has(t, ask(f, host, HISTORY), `"actor":"graphql","reason":"definition mutation"`)
	has(t, ask(f, host, `mutation { updateWorkflowDefinitionPrompt(input: {workflowName: "demo", expectedVersionId: "1", expectedRevision: 1, reason: "private-older", nodeId: "n", field: "prompt", text: "b"}) { version { revision } } }`), `"revision":2`)
	has(t, ask(f, host, `mutation { undoWorkflowDefinition(input: {workflowName: "demo", expectedVersionId: "2", expectedRevision: 2, reason: "newer"}) { version { revision } } }`), `"revision":3`)

	// A competing writer makes the real reader fail on the populated store.
	writer, writer_error := catalog.open(f.root, .Existing, context.allocator)
	if testing.expect_value(t, writer_error, catalog.Error.None) {
		busy := ask(f, host, HISTORY)
		has(t, busy, "definition_unavailable")
		testing.expect(t, !strings.contains(busy, "auditId") && !strings.contains(busy, "graphql") && !strings.contains(busy, "private-older"), busy)
		testing.expect_value(t, catalog.close(&writer), catalog.Error.None)
	}
	has(t, ask(f, host, HISTORY), `"reason":"newer"`)

	host.api.hooks.project_audit = redact_audit
	redacted := ask(f, host, HISTORY)
	has(t, redacted, `"actor":"hidden-actor","reason":"hidden-reason"`)
	testing.expect(t, !strings.contains(redacted, "private-older") && !strings.contains(redacted, "graphql"), redacted)

	host.api.hooks.project_audit = refuse_older_audit
	refused := ask(f, host, IDS)
	has(t, refused, "projection_failed")
	testing.expect(t, !strings.contains(refused, "auditId") && !strings.contains(refused, "private-older"), refused)

	host.api.principal.grants = {}
	has(t, ask(f, host, IDS), "scope_insufficient")
	host.api.principal.grants = {.Read}
	host.caller.read = false
	has(t, ask(f, host, IDS), "definition_unavailable")
}

@(test)
definition_public_source_bindings_refuse_unsafe_paths :: proc(t: ^testing.T) {
	f := new(Fixture)
	defer free(f)
	if !open_fixture(t, f) {
		testing.expect(t, false, "cannot create the private fixture")
		return
	}
	defer close_fixture(f)
	link := strings.clone_to_cstring(strings.concatenate({f.dir, "/link.json"}, context.temp_allocator), context.temp_allocator)
	testing.expect(t, posix.symlink("source.json", link) == .OK)
	host := new(Definition_Host)
	defer free(host)
	definition_host_init(host, f.root, {principal = "local", read = true}, false, context.allocator)
	defer definition_host_destroy(host)
	for binding in ([8]string{"demo=link.json", "demo=../source.json", "demo=/etc/hosts", "demo=absent.json", "demo=no/source.json", "bad name=source.json", "demo=", "source.json"}) {
		testing.expect(t, !definition_host_bind(host, f.fd, binding), binding)
	}
	testing.expect(t, definition_host_bind(host, f.fd, "demo=source.json"))
	testing.expect(t, !definition_host_bind(host, f.fd, "demo=source.json"))
}
