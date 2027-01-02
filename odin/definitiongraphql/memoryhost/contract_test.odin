#+test
package memoryhost

// The public wire contract against a typed host. The first two tests port
// fixture_fences_and_projects_real_history and
// source_import_export_reopens_and_fences_access.

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import dg ".."
import dr "../../definitionretention"
import gql "../../../vendor/odin-graphql/graphql"

@(private = "file")
ALL :: dg.Grants{.Read, .Author, .Source}

@(private = "file")
Bench :: struct {
	arena: virtual.Arena,
	host:  Host,
	api:   dg.Api,
}

@(private = "file")
start :: proc(t: ^testing.T, grants: dg.Grants = ALL) -> ^Bench {
	b := new(Bench)
	testing.expect(t, virtual.arena_init_growing(&b.arena) == nil)
	init(&b.host, virtual.arena_allocator(&b.arena))
	dg.init(&b.api, {id = "alice", grants = grants}, hooks(&b.host))
	return b
}

@(private = "file")
stop :: proc(b: ^Bench) {
	virtual.arena_destroy(&b.arena)
	free(b)
}

@(private = "file")
send :: proc(t: ^testing.T, b: ^Bench, body: string) -> (string, gql.Outcome) {
	response, err := dg.execute(&b.api, dg.principal(&b.api), transmute([]u8)body, b.host.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	return string(response.body), response.outcome
}

@(private = "file")
ask :: proc(t: ^testing.T, b: ^Bench, query: string) -> string {
	quoted := dg.json_write({kind = .String, text = query}, b.host.allocator)
	body, _ := send(t, b, strings.concatenate({`{"query":`, quoted, `}`}, b.host.allocator))
	return body
}

// GraphQL braces collide with fmt verbs, so templates are filled by position.
@(private = "file")
fill :: proc(template: string, parts: ..string) -> string {
	out := template
	for part in parts {out, _ = strings.replace(out, "%s", part, 1, context.temp_allocator)}
	return out
}

@(private = "file")
has :: proc(t: ^testing.T, body, want: string, loc := #caller_location) {
	testing.expectf(t, strings.contains(body, want), "missing %q in %.600s", want, body, loc = loc)
}

@(private = "file")
refused :: proc(t: ^testing.T, body: string, failure: dg.Domain_Error, loc := #caller_location) {
	has(t, body, fmt.tprintf(`"message":"%s"`, dg.DOMAIN_MESSAGES[failure]), loc)
}

@(private = "file")
PATCH_NAME :: `mutation { updateWorkflowDefinition(input: {workflowName: "safe", expectedVersionId: "1", expectedRevision: 1, patchJson: "[{\"op\":\"replace\",\"path\":\"/name\",\"value\":\"two\"}]"}) { version { versionId revision documentJson } } }`

@(private = "file")
UNDO_TWO :: `mutation { undoWorkflowDefinition(input: {workflowName: "safe", expectedVersionId: "2", expectedRevision: 2}) { version { versionId revision } } }`

@(test)
contract_fences_and_projects_history :: proc(t: ^testing.T) {
	b := start(t)
	defer stop(b)
	read := ask(t, b, `{ workflowDefinition(workflowName: "safe") { versionId revision documentJson } }`)
	has(t, read, `"revision":1`)
	testing.expect(t, !strings.contains(read, "private-sentinel"))
	has(t, ask(t, b, PATCH_NAME), `"versionId":"2","revision":2`)
	refused(t, ask(t, b, PATCH_NAME), .Definition_Conflict_Or_Invalid)
	testing.expect_value(t, b.host.publications, 1)

	b.api.principal.grants = {.Read}
	refused(t, ask(t, b, UNDO_TWO), .Scope_Insufficient)
	b.api.principal.grants = ALL

	refused(t, ask(t, b, `{ workflowDefinition(workflowName: "safe", versionId: "9") { documentJson } }`), .Definition_Unavailable)
	refused(t, ask(t, b, `{ workflowDefinitionDiff(workflowName: "safe", fromVersionId: "1", toVersionId: "9") { path } }`), .Definition_Unavailable)
	diff := ask(t, b, `{ workflowDefinitionDiff(workflowName: "safe", fromVersionId: "1", toVersionId: "2") { path op before after } }`)
	has(t, diff, `{"path":"/name","op":"replace","before":"\"one\"","after":"\"two\""}`)
	testing.expect(t, !strings.contains(diff, "private-sentinel"))
	has(t, ask(t, b, UNDO_TWO), `"versionId":"1","revision":3`)
	// The earlier version is current again and its old revision stays dead.
	refused(t, ask(t, b, PATCH_NAME), .Definition_Conflict_Or_Invalid)
	testing.expect_value(t, b.host.publications, 2)
}

@(test)
contract_source_import_export_and_access :: proc(t: ^testing.T) {
	b := start(t)
	defer stop(b)
	remove(&b.host, SAFE)
	has(t, ask(t, b, `{ workflowDefinition(workflowName: "safe") { versionId } }`), `"workflowDefinition":null`)
	set_source(&b.host, SAFE, `{"name":"demo"}`)
	IMPORT :: `mutation { importWorkflowDefinition(input: {workflowName: "safe"}) { outcome version { versionId revision } diff { path after } } }`
	has(t, ask(t, b, IMPORT), `"outcome":"seeded"`)
	has(t, ask(t, b, IMPORT), `"outcome":"unchanged"`)
	EXPORT :: `mutation { exportWorkflowDefinition(input: {workflowName: "safe"}) { files { path content } wroteToSource } }`
	exported := ask(t, b, EXPORT)
	has(t, exported, `"path":"workflow.json"`)
	has(t, exported, `"wroteToSource":false`)
	WRITE :: `mutation { exportWorkflowDefinition(input: {workflowName: "safe", writeToSource: true}) { wroteToSource } }`
	refused(t, ask(t, b, WRITE), .Definition_Unavailable)
	b.host.allow_export = true
	has(t, ask(t, b, WRITE), `"wroteToSource":true`)
	testing.expect_value(t, b.host.exported, `{"name":"demo"}`)

	has(t, ask(t, b, `mutation { updateWorkflowDefinition(input: {workflowName: "safe", expectedVersionId: "1", expectedRevision: 1, patchJson: "[{\"op\":\"add\",\"path\":\"/description\",\"value\":\"synthetic\"}]"}) { version { documentJson } } }`), "synthetic")
	has(t, ask(t, b, `{ workflowDefinitionDiff(workflowName: "safe", againstFile: true) { path op } }`), `{"path":"/description","op":"remove"}`)
	has(t, ask(t, b, `mutation { undoWorkflowDefinition(input: {workflowName: "safe", expectedVersionId: "2", expectedRevision: 2, reason: "synthetic undo"}) { version { versionId } } }`), `"versionId":"1"`)
	audit := ask(t, b, `{ workflowDefinitionHistory(workflowName: "safe", limit: 1) { actor reason operation retained createdAt } }`)
	has(t, audit, `"actor":"redacted-actor","reason":"redacted-reason","operation":"undo","retained":true`)
	refused(t, ask(t, b, `{ workflowDefinition(workflowName: "safe", storeScope: "other") { versionId } }`), .Definition_Unavailable)
	refused(t, ask(t, b, `{ workflowDefinitionHistory(workflowName: "safe", nodeId: "n") { auditId } }`), .Definition_Unavailable)

	set_source(&b.host, SAFE, `{"name":"next"}`)
	differs := ask(t, b, IMPORT)
	has(t, differs, `"outcome":"differs"`)
	has(t, differs, `"path":"/name"`)
	before := b.host.publications
	refused(t, ask(t, b, `mutation { importWorkflowDefinition(input: {workflowName: "safe", force: true}) { outcome } }`), .Definition_Conflict_Or_Invalid)
	refused(t, ask(t, b, `mutation { importWorkflowDefinition(input: {workflowName: "safe", historyRetention: -1}) { outcome } }`), .Invalid_Retention)
	refused(t, ask(t, b, `mutation { importWorkflowDefinition(input: {workflowName: "safe", historyRetention: 10001}) { outcome } }`), .Invalid_Retention)
	testing.expect_value(t, b.host.publications, before)
	forced := ask(t, b, `mutation { importWorkflowDefinition(input: {workflowName: "safe", force: true, expectedVersionId: "1", expectedRevision: 3, reason: "synthetic force", historyRetention: 0}) { outcome version { revision } diff { path } } }`)
	has(t, forced, `"outcome":"forceUpdated","version":{"revision":4},"diff":[]`)
	testing.expect_value(t, b.host.last_retention, 0)
	b.api.hooks.supports_retention = false
	refused(t, ask(t, b, `mutation { importWorkflowDefinition(input: {workflowName: "safe", historyRetention: 1}) { outcome } }`), .Definition_Unavailable)
}

@(test)
contract_grant_matrix_refuses_before_any_effect :: proc(t: ^testing.T) {
	b := start(t)
	defer stop(b)
	set_source(&b.host, SAFE, `{"name":"demo"}`)
	fence := `workflowName: "safe", expectedVersionId: "1", expectedRevision: 1`
	for op in dg.Operation {
		name := dg.OPERATION_NAMES[op]
		query: string
		switch op {
		case .History: query = `{ workflowDefinitionHistory(workflowName: "safe") { auditId } }`
		case .Definition: query = `{ workflowDefinition(workflowName: "safe") { versionId } }`
		case .Diff: query = `{ workflowDefinitionDiff(workflowName: "safe") { path } }`
		case .Update, .Update_Prompt:
			query = fmt.tprintf(`mutation {{ %s(input: {{%s, patchJson: "[]", nodeId: "n", field: "prompt", text: "x"}) {{ version {{ revision }} }} }}`, name, fence)
		case .Restore, .Undo, .Redo:
			query = fmt.tprintf(`mutation {{ %s(input: {{%s, versionId: "1"}) {{ version {{ revision }} }} }}`, name, fence)
		case .Import: query = `mutation { importWorkflowDefinition(input: {workflowName: "safe"}) { outcome } }`
		case .Export: query = `mutation { exportWorkflowDefinition(input: {workflowName: "safe"}) { wroteToSource } }`
		}
		for grant in dg.Grant {
			if grant not_in dg.REQUIRED_GRANTS[op] {continue}
			b.api.principal.grants = ALL - {grant}
			refused(t, ask(t, b, query), .Scope_Insufficient)
		}
	}
	testing.expect_value(t, b.host.publications, 0)
}

@(test)
contract_selected_documents_need_source :: proc(t: ^testing.T) {
	b := start(t, {.Read, .Author})
	defer stop(b)
	protected := [?]string {
		`{ workflowDefinition(workflowName: "safe") { documentJson } }`,
		`{ a: workflowDefinition(workflowName: "safe") { d: documentJson } }`,
		`{ workflowDefinition(workflowName: "safe") { ...F } } fragment F on WorkflowDefinitionVersion { documentJson }`,
		`{ workflowDefinition(workflowName: "safe") { ... on WorkflowDefinitionVersion { documentJson @include(if: true) } } }`,
		`mutation { updateWorkflowDefinitionPrompt(input: {workflowName: "safe", expectedVersionId: "1", expectedRevision: 1, nodeId: "n", field: "prompt", text: "x"}) { version { ...F } } } fragment F on WorkflowDefinitionVersion { documentJson }`,
	}
	for query in protected {refused(t, ask(t, b, query), .Scope_Insufficient)}
	testing.expect_value(t, b.host.publications, 0)
	has(t, ask(t, b, `{ workflowDefinition(workflowName: "safe") { revision documentJson @include(if: false) versionId } }`), `"revision":1`)
	has(t, ask(t, b, `mutation { updateWorkflowDefinitionPrompt(input: {workflowName: "safe", expectedVersionId: "1", expectedRevision: 1, nodeId: "n", field: "prompt", text: "x"}) { version { revision } } }`), `"revision":2`)
}

@(test)
contract_history_limits :: proc(t: ^testing.T) {
	b := start(t)
	defer stop(b)
	flow := find(&b.host, SAFE)
	for _ in 0 ..< dg.MAX_HISTORY_LIMIT + 1 {record(&b.host, flow, "update", "a", "r")}
	QUERY :: `{ workflowDefinitionHistory(workflowName: "safe"%s) { auditId workflowName versionId operation actor reason createdAt retained } }`
	for test in ([3][2]i64{{0, 0}, {100, 100}, {1000, 1000}}) {
		body := ask(t, b, fill(QUERY, fmt.tprintf(", limit: %d", test[0])))
		testing.expect_value(t, strings.count(body, `"auditId"`), int(test[1]))
		testing.expect(t, !strings.contains(body, `"errors"`))
	}
	testing.expect_value(t, strings.count(ask(t, b, fill(QUERY, "")), `"auditId"`), dg.DEFAULT_HISTORY_LIMIT)
	for bad in ([2]string{", limit: -1", ", limit: 1001"}) {
		refused(t, ask(t, b, fill(QUERY, bad)), .Invalid_Limit)
	}
}

@(test)
contract_input_refusals_change_nothing :: proc(t: ^testing.T) {
	b := start(t)
	defer stop(b)
	UPDATE :: `mutation { updateWorkflowDefinition(input: {workflowName: "safe", expectedVersionId: "%s", expectedRevision: %s%s}) { version { revision } } }`
	cases := [?]struct {
		version, revision, rest: string,
		failure:                 dg.Domain_Error,
	} {
		{"1", "1", "", .Invalid_Patch},
		{"1", "1", `, patchJson: "{}"`, .Invalid_Patch},
		{"01", "1", `, patchJson: "[]"`, .Invalid_Version},
		{"1", "2147483647", `, patchJson: "[]"`, .Revision_Out_Of_Range},
		{"1", "1", `, patchJson: "[]"`, .Definition_Conflict_Or_Invalid},
		{"1", "1", `, reason: " ", patchJson: "[]"`, .Definition_Conflict_Or_Invalid},
		{"1", "1", `, patchJson: "[{\"op\":\"test\",\"path\":\"/name\",\"value\":\"no\"}]"`, .Definition_Conflict_Or_Invalid},
		{"2", "1", `, patchJson: "[{\"op\":\"remove\",\"path\":\"/prompt\"}]"`, .Definition_Conflict_Or_Invalid},
	}
	for c in cases {
		refused(t, ask(t, b, fill(UPDATE, c.version, c.revision, c.rest)), c.failure)
	}
	refused(t, ask(t, b, `mutation { restoreWorkflowDefinition(input: {workflowName: "safe", expectedVersionId: "1", expectedRevision: 1}) { version { revision } } }`), .Invalid_Version)
	refused(t, ask(t, b, `mutation { updateWorkflowDefinitionPrompt(input: {workflowName: "safe", expectedVersionId: "1", expectedRevision: 1}) { version { revision } } }`), .Invalid_Prompt)
	refused(t, ask(t, b, `{ workflowDefinition(workflowName: "../safe") { versionId } }`), .Workflow_Not_Found)
	for rejected in ([3]string{
		`{ a: workflowDefinition(workflowName: "safe") { versionId } b: workflowDefinition(workflowName: "safe") { versionId } }`,
		`mutation { undoWorkflowDefinition(input: {workflowName: "safe", expectedVersionId: "1", expectedRevision: 1, path: "/tmp"}) { version { revision } } }`,
		`{ workflowDefinition(workflowName: 7) { versionId } }`,
	}) {
		testing.expect(t, !strings.contains(ask(t, b, rejected), `"data"`), rejected)
	}
	testing.expect_value(t, b.host.publications, 0)
}

@(test)
contract_retry_projection_and_response_bounds :: proc(t: ^testing.T) {
	b := start(t)
	defer stop(b)
	PROMPT :: `mutation { updateWorkflowDefinitionPrompt(input: {workflowName: "safe", expectedVersionId: "1", expectedRevision: 1, requestId: "r1", nodeId: "n", field: "prompt", text: "%s"}) { version { %s } } }`

	b.host.refuse_project = true
	refused(t, ask(t, b, fill(PROMPT, "x", "revision")), .Projection_Failed)
	b.host.refuse_project = false

	// Many copies of one large document cannot fit the response, so nothing is
	// published.
	flow := find(&b.host, SAFE)
	flow.docs[1] = strings.concatenate({`{"name":"one","prompt":"p","big":"`, strings.repeat("x", 400_000, b.host.allocator), `"}`}, b.host.allocator)
	copies := strings.builder_make(b.host.allocator)
	for i in 0 ..< 24 {fmt.sbprintf(&copies, "d%d: documentJson ", i)}
	body := ask(t, b, fill(PROMPT, "x", strings.to_string(copies)))
	has(t, body, `"code":"RESOURCE_LIMIT"`)
	testing.expect_value(t, b.host.publications, 0)

	first := ask(t, b, fill(PROMPT, "x", "versionId revision"))
	has(t, first, `"versionId":"2","revision":2`)
	testing.expect_value(t, ask(t, b, fill(PROMPT, "x", "versionId revision")), first)
	refused(t, ask(t, b, fill(PROMPT, "y", "versionId revision")), .Definition_Conflict_Or_Invalid)
	testing.expect_value(t, b.host.publications, 1)
}

// Send one named operation whose arguments all arrive as variables and compare
// the whole response.
@(private = "file")
exchange :: proc(t: ^testing.T, b: ^Bench, document, variables, want: string, loc := #caller_location) {
	quoted := dg.json_write({kind = .String, text = document}, b.host.allocator)
	body, _ := send(t, b, strings.concatenate({`{"query":`, quoted, `,"variables":`, variables, `}`}, b.host.allocator))
	testing.expect_value(t, body, want, loc = loc)
}

@(test)
contract_variables_reach_every_root :: proc(t: ^testing.T) {
	b := start(t)
	defer stop(b)
	set_source(&b.host, SAFE, `{"name":"demo","prompt":"source"}`)

	exchange(t, b,
		`query Q($n: String!, $v: String) { workflowDefinition(workflowName: $n, versionId: $v) { versionId revision documentJson @skip(if: true) } }`,
		`{"n":"safe","v":null}`,
		`{"data":{"workflowDefinition":{"versionId":"1","revision":1}}}`)
	exchange(t, b,
		`mutation M($i: DefinitionUpdateInput!) { updateWorkflowDefinition(input: $i) { version { versionId revision } } }`,
		`{"i":{"workflowName":"safe","expectedVersionId":"1","expectedRevision":1,"reason":null,"patchJson":"[{\"op\":\"replace\",\"path\":\"/name\",\"value\":\"two\"}]"}}`,
		`{"data":{"updateWorkflowDefinition":{"version":{"versionId":"2","revision":2}}}}`)
	exchange(t, b,
		`query Q($n: String!, $a: String, $z: String) { workflowDefinitionDiff(workflowName: $n, fromVersionId: $a, toVersionId: $z) { path op before after } }`,
		`{"n":"safe","a":"1","z":"2"}`,
		`{"data":{"workflowDefinitionDiff":[{"path":"/name","op":"replace","before":"\"one\"","after":"\"two\""}]}}`)
	exchange(t, b,
		`mutation M($i: DefinitionUpdateInput!) { updateWorkflowDefinitionPrompt(input: $i) { version { versionId revision } } }`,
		`{"i":{"workflowName":"safe","expectedVersionId":"2","expectedRevision":2,"nodeId":"n","field":"prompt","text":"next"}}`,
		`{"data":{"updateWorkflowDefinitionPrompt":{"version":{"versionId":"3","revision":3}}}}`)
	exchange(t, b,
		`mutation M($i: DefinitionNavigationInput!) { undoWorkflowDefinition(input: $i) { version { versionId revision } } }`,
		`{"i":{"workflowName":"safe","expectedVersionId":"3","expectedRevision":3}}`,
		`{"data":{"undoWorkflowDefinition":{"version":{"versionId":"2","revision":4}}}}`)
	exchange(t, b,
		`mutation M($i: DefinitionNavigationInput!) { redoWorkflowDefinition(input: $i) { version { versionId revision } } }`,
		`{"i":{"workflowName":"safe","expectedVersionId":"2","expectedRevision":4}}`,
		`{"data":{"redoWorkflowDefinition":{"version":{"versionId":"3","revision":5}}}}`)
	exchange(t, b,
		`mutation M($i: DefinitionNavigationInput!) { restoreWorkflowDefinition(input: $i) { version { versionId revision } } }`,
		`{"i":{"workflowName":"safe","expectedVersionId":"3","expectedRevision":5,"versionId":"1"}}`,
		`{"data":{"restoreWorkflowDefinition":{"version":{"versionId":"6","revision":6}}}}`)
	exchange(t, b,
		`mutation M($i: DefinitionImportInput!) { importWorkflowDefinition(input: $i) { outcome version { versionId revision } } }`,
		`{"i":{"workflowName":"safe","force":true,"expectedVersionId":"6","expectedRevision":6,"reason":"synthetic"}}`,
		`{"data":{"importWorkflowDefinition":{"outcome":"forceUpdated","version":{"versionId":"7","revision":7}}}}`)
	exchange(t, b,
		`mutation M($i: DefinitionExportInput!) { exportWorkflowDefinition(input: $i) { files { path content } wroteToSource } }`,
		`{"i":{"workflowName":"safe","versionId":"1","writeToSource":false}}`,
		`{"data":{"exportWorkflowDefinition":{"files":[{"path":"workflow.json","content":"{\"name\":\"one\",\"prompt\":\"first\"}"}],"wroteToSource":false}}}`)
	exchange(t, b,
		`query Q($n: String!, $l: Int) { workflowDefinitionHistory(workflowName: $n, limit: $l) { operation versionId } }`,
		`{"n":"safe","l":1}`,
		`{"data":{"workflowDefinitionHistory":[{"operation":"update","versionId":"7"}]}}`)
	testing.expect_value(t, b.host.publications, 6)
}

@(test)
contract_version_ids_do_not_cross_workflows :: proc(t: ^testing.T) {
	b := start(t)
	defer stop(b)
	// Give the two workflows disjoint version numbers.
	init(&b.host, virtual.arena_allocator(&b.arena), 7)
	for query in ([4]string {
		`{ workflowDefinition(workflowName: "safe", versionId: "1") { versionId } }`,
		`{ workflowDefinition(workflowName: "other", versionId: "7") { versionId } }`,
		`{ workflowDefinitionDiff(workflowName: "safe", fromVersionId: "1", toVersionId: "7") { path } }`,
		`mutation { exportWorkflowDefinition(input: {workflowName: "safe", versionId: "1"}) { wroteToSource } }`,
	}) {
		refused(t, ask(t, b, query), .Definition_Unavailable)
	}
	refused(t, ask(t, b, `mutation { restoreWorkflowDefinition(input: {workflowName: "safe", expectedVersionId: "7", expectedRevision: 7, versionId: "1"}) { version { revision } } }`), .Definition_Conflict_Or_Invalid)
	testing.expect_value(t, b.host.publications, 0)
}

@(test)
contract_patch_size_ceiling :: proc(t: ^testing.T) {
	b := start(t)
	defer stop(b)
	QUERY :: `mutation M($i: DefinitionUpdateInput!) { updateWorkflowDefinition(input: $i) { version { revision } } }`
	variables :: proc(b: ^Bench, value_bytes: int) -> (string, int) {
		a := b.host.allocator
		patch := strings.concatenate({`[{"op":"add","path":"/big","value":"`, strings.repeat("x", value_bytes, a), `"}]`}, a)
		quoted := dg.json_write({kind = .String, text = patch}, a)
		return strings.concatenate({`{"i":{"workflowName":"safe","expectedVersionId":"1","expectedRevision":1,"patchJson":`, quoted, `}}`}, a), len(patch)
	}

	over, over_bytes := variables(b, dg.MAX_PATCH_BYTES)
	testing.expect(t, over_bytes > dg.MAX_PATCH_BYTES)
	exchange(t, b, QUERY, over, `{"data":null,"errors":[{"message":"invalid_patch","extensions":{"code":"RESOLVER"}}]}`)
	testing.expect_value(t, b.host.publications, 0)

	// Leaves room for the rest of the document below the same ceiling.
	near, near_bytes := variables(b, dg.MAX_PATCH_BYTES - 256)
	testing.expect(t, near_bytes <= dg.MAX_PATCH_BYTES && near_bytes > dg.MAX_PATCH_BYTES - 256)
	exchange(t, b, QUERY, near, `{"data":{"updateWorkflowDefinition":{"version":{"revision":2}}}}`)
	testing.expect_value(t, b.host.publications, 1)
}

// Refuses every allocation after the first `remaining` ones. Frees always reach
// the backing allocator, so leaks and bad frees are still detected.
@(private = "file")
Failing :: struct {
	backing:   mem.Allocator,
	remaining: int,
}

@(private = "file")
failing_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	failing := cast(^Failing)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if failing.remaining == 0 {return nil, .Out_Of_Memory}
		failing.remaining -= 1
	}
	return failing.backing.procedure(failing.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
contract_allocation_failure_never_publishes_a_partial_document :: proc(t: ^testing.T) {
	quoted_patch := dg.json_write({kind = .String, text = PATCH_NAME}, context.temp_allocator)
	body := strings.concatenate({`{"query":`, quoted_patch, `}`}, context.temp_allocator)
	completed := false
	for allowed := 0; allowed < 1000 && !completed; allowed += 1 {
		b := start(t)
		failing := Failing{context.allocator, allowed}
		allocator := mem.Allocator{failing_allocate, &failing}
		response, err := dg.execute(&b.api, dg.principal(&b.api), transmute([]u8)body, allocator)
		// .Data is the zero outcome, so an absent body is not a success.
		completed = err == .None && response.body != nil && response.outcome == .Data
		if !completed {
			testing.expect_value(t, err, gql.Exec_Error.Out_Of_Memory)
			testing.expect(t, response.body == nil)
		}
		flow := find(&b.host, SAFE)
		if b.host.publications == 0 {
			testing.expect(t, !completed, "success without a publication")
			testing.expect_value(t, flow.revision, 1)
			testing.expect_value(t, flow.docs[1], INITIAL_SAFE)
		} else {
			// A failure after the commit may hide the answer, never the content.
			testing.expect_value(t, b.host.publications, 1)
			testing.expect_value(t, flow.revision, 2)
			testing.expect_value(t, flow.docs[2], `{"name":"two","prompt":"first","secret":"private-sentinel"}`)
		}
		if response.body != nil {gql.destroy_response(&response, allocator)}
		stop(b)
	}
	testing.expect(t, completed, "no allocation budget completed the request")
	allocation_read_sweep(t, `{ workflowDefinitionHistory(workflowName: "safe") { auditId } }`,
		`{"data":{"workflowDefinitionHistory":[{"auditId":"1"}]}}`, {.Read})
	allocation_read_sweep(t, `{ workflowDefinitionDiff(workflowName: "safe", againstFile: true) { path op } }`,
		`{"data":{"workflowDefinitionDiff":[{"path":"/name","op":"replace"}]}}`, ALL)
	allocation_read_sweep(t, `mutation { exportWorkflowDefinition(input: {workflowName: "safe"}) { files { path } wroteToSource } }`,
		`{"data":{"exportWorkflowDefinition":{"files":[{"path":"workflow.json"}],"wroteToSource":false}}}`, ALL)
}

@(private = "file")
allocation_read_sweep :: proc(t: ^testing.T, query, want: string, grants: dg.Grants) {
	b := start(t, grants)
	defer stop(b)
	flow := find(&b.host, SAFE)
	record(&b.host, flow, "import", "alice", "fixture")
	set_source(&b.host, SAFE, `{"name":"changed","prompt":"first","secret":"private-sentinel"}`)
	quoted := dg.json_write({kind = .String, text = query}, b.host.allocator)
	body := strings.concatenate({`{"query":`, quoted, `}`}, b.host.allocator)
	for allowed in 0 ..< 1000 {
		failing := Failing{context.allocator, allowed}
		allocator := mem.Allocator{failing_allocate, &failing}
		response, err := dg.execute(&b.api, dg.principal(&b.api), transmute([]u8)body, allocator)
		defer gql.destroy_response(&response, allocator)
		testing.expect_value(t, b.host.publications, 0)
		testing.expect_value(t, flow.docs[1], INITIAL_SAFE)
		testing.expect_value(t, b.host.exported, "")
		if err == .None {
			testing.expect_value(t, response.outcome, gql.Outcome.Data)
			testing.expect_value(t, string(response.body), want)
			return
		}
		testing.expect_value(t, err, gql.Exec_Error.Out_Of_Memory)
		testing.expect(t, response.body == nil)
	}
	testing.expect(t, false, "no allocation budget completed the read")
}

@(private = "file")
Selection_Probe :: struct {
	calls: int,
	safe:  bool,
	fields: [1]gql.Field_Value,
}

@(private = "file")
record_selection :: proc(host, who: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	probe := cast(^Selection_Probe)host
	probe.calls += 1
	name, found := gql.value_get(args, "workflowName")
	probe.safe = found && name.kind == .String && name.s == SAFE && kind == .Query && field == "workflowDefinition"
	if !probe.safe {return {}, .Failed}
	probe.fields = {{"revision", gql.v_int(1)}}
	return gql.v_obj(probe.fields[:]), .None
}

@(private = "file")
allow_selection :: proc(host, who: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	return .Allow
}

@(test)
contract_variables_operation_name_and_retention :: proc(t: ^testing.T) {
	b := start(t)
	defer stop(b)
	TWO :: `{"query":"query A($n: String!) { picked: workflowDefinition(workflowName: $n) { revision } } query B { workflowDefinition(workflowName: \"other\") { revision } }","operationName":"A","variables":{"n":"safe"}}`
	ONE :: `{"query":"query A($n: String!) { picked: workflowDefinition(workflowName: $n) { revision } }","operationName":"%s","variables":{"n":"safe"}}`
	WANT :: `{"data":{"picked":{"revision":1}}}`
	body, outcome := send(t, b, TWO)
	testing.expect_value(t, outcome, gql.Outcome.Rejected)
	has(t, body, `"code":"RESOURCE_LIMIT"`)
	has(t, body, `"limit":"root_fields"`)
	testing.expect_value(t, b.host.publications, 0)
	testing.expect_value(t, b.host.audit_id, 0)
	testing.expect_value(t, b.host.resolutions, 0)
	body, outcome = send(t, b, fill(ONE, "A"))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, body, WANT)
	_, outcome = send(t, b, fill(ONE, "Wrong"))
	testing.expect_value(t, outcome, gql.Outcome.Rejected)
	testing.expect_value(t, b.host.resolutions, 1)

	storage: dg.Schema_Storage
	registered := dg.register(&storage, record_selection)
	schema := gql.Schema{types = registered.types, queries = registered.queries, mutations = registered.mutations}
	lim := dg.limits()
	lim.root_fields = 2
	probe: Selection_Probe
	server, mount_err := gql.mount(schema, allow_selection, &probe, lim)
	testing.expect_value(t, mount_err, gql.Config_Error.None)
	allocator := context.allocator
	selected, err := gql.execute_json(&server, &probe, transmute([]u8)string(TWO), lim, allocator)
	defer gql.destroy_response(&selected, allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expect_value(t, selected.outcome, gql.Outcome.Data)
	testing.expect_value(t, string(selected.body), WANT)
	testing.expect_value(t, probe.calls, 1)
	testing.expect(t, probe.safe)

	has(t, ask(t, b, PATCH_NAME), `"revision":2`)
	has(t, ask(t, b, `mutation { updateWorkflowDefinitionPrompt(input: {workflowName: "safe", expectedVersionId: "2", expectedRevision: 2, nodeId: "n", field: "prompt", text: "x"}) { version { revision } } }`), `"revision":3`)

	// Cleanup removes the middle entry and retires the old fence although the
	// cursor version is unchanged.
	testing.expect_value(t, prune(&b.host, SAFE, 3, 3, 1), dr.Status.Applied)
	testing.expect_value(t, len(find(&b.host, SAFE).branch), 2)
	UNDO :: `mutation { undoWorkflowDefinition(input: {workflowName: "safe", expectedVersionId: "3", expectedRevision: %s}) { version { versionId revision } } }`
	refused(t, ask(t, b, fill(UNDO, "3")), .Definition_Conflict_Or_Invalid)
	has(t, ask(t, b, fill(UNDO, "4")), `"versionId":"1","revision":5`)
}
