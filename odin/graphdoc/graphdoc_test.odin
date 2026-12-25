#+test
#+build darwin
package graphdoc

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import flowapi "../flowapi"
import ss "../sessionstatus"
import gql "../../vendor/odin-graphql/graphql"
import "../../vendor/odin-graphql/graphql/transport"

// Three nodes, three steps, two dependencies.
@(private = "file")
WORKFLOW :: `{"format":"noko-local-v1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"CANARY-PROMPT"},{"id":"copy","kind":"pass"},{"id":"tail","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"tail"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`

@(private = "file")
STATUS :: `{ sessionStatus { sessionId revision terminal { cause } } }`

@(private = "file")
Fake :: struct {
	calls:  int,
	status: ss.Session_Status,
	ok:     bool,
}

@(private = "file")
fake_read :: proc(ctx: rawptr, root: string, id: u64) -> (ss.Session_Status, bool) {
	fake := cast(^Fake)ctx
	fake.calls += 1
	return fake.status, fake.ok
}

@(private = "file")
fake_target :: proc(fake: ^Fake) -> Runtime_Target {
	return {root = "/CANARY-ROOT", session_id = 7, read = fake_read, read_ctx = fake}
}

@(private = "file")
fixture :: proc(t: ^testing.T, content: string) -> (dir, path: string) {
	made, err := os.make_directory_temp("", "graphdoc-", context.temp_allocator)
	testing.expect(t, err == nil, "temporary directory")
	path = strings.concatenate({made, "/workflow.json"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file_from_string(path, content) == nil, "fixture")
	return made, path
}

// Execute one request on a fresh call and report what was dispatched.
@(private = "file")
run :: proc(t: ^testing.T, target: Target, request: Request) -> (text: string, outcome: gql.Outcome, code: gql.Error_Code, dispatches: int) {
	call: Call
	testing.expect_value(t, call_open(&call, target, context.allocator), Local_Error.None)
	defer call_close(&call)
	response, err := call_submit(&call, request)
	testing.expect_value(t, err, Local_Error.None)
	defer gql.destroy_response(&response, context.allocator)
	return strings.clone(string(response.body), context.temp_allocator), response.outcome, response.code, call_observe(&call).dispatches
}

@(test)
file_documents_select_coerce_and_merge :: proc(t: ^testing.T) {
	dir, path := fixture(t, WORKFLOW)
	defer os.remove_all(dir)
	target := File_Target{path = path}
	page := Request{document = `query Page($o:Int!){ n: nodes(offset:$o,limit:1){index} }`, variables = `{"o":2}`}
	text, outcome, _, dispatches := run(t, target, page)
	testing.expect_value(t, text, `{"data":{"n":[{"index":2}]}}`)
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, dispatches, 1)

	two := `query A { metadata { nodeCount } } query B { metadata { stepCount dependencyCount } }`
	text, _, _, _ = run(t, target, {document = two, operation_name = "B"})
	testing.expect_value(t, text, `{"data":{"metadata":{"stepCount":3,"dependencyCount":2}}}`)

	merged := `{ metadata { nodeCount } ...M metadata { nodeCount } } fragment M on Query { metadata { nodeCount } }`
	text, _, _, dispatches = run(t, target, {document = merged})
	testing.expect_value(t, text, `{"data":{"metadata":{"nodeCount":3}}}`)
	testing.expect_value(t, dispatches, 1)

	text, _, _, dispatches = run(t, target, {document = `{ metadata { nodeCount @skip(if: true) stepCount } }`})
	testing.expect_value(t, text, `{"data":{"metadata":{"stepCount":3}}}`)

	// Each changed input is observable.
	text, outcome, _, _ = run(t, target, {document = page.document, variables = `{"o":1}`})
	testing.expect_value(t, text, `{"data":{"n":[{"index":1}]}}`)
	_, outcome, _, dispatches = run(t, target, {document = page.document, variables = `{"o":"2"}`})
	testing.expect(t, outcome != .Data && dispatches == 0, "a string offset was accepted")
	text, _, _, _ = run(t, target, {document = `{ nodes(offset:0,limit:2){index} }`})
	testing.expect_value(t, text, `{"data":{"nodes":[{"index":0},{"index":1}]}}`)
	_, outcome, _, dispatches = run(t, target, {document = page.document, operation_name = "page", variables = `{"o":2}`})
	testing.expect(t, outcome != .Data && dispatches == 0, "operation names must match case")
}

@(test)
file_rejections_never_dispatch :: proc(t: ^testing.T) {
	dir, path := fixture(t, WORKFLOW)
	defer os.remove_all(dir)
	target := File_Target{path = path}
	refused := []Request {
		{document = `mutation { metadata { nodeCount } }`},
		{document = `subscription { metadata { nodeCount } }`},
		{document = `query A { metadata { nodeCount } } mutation B { metadata { nodeCount } }`, operation_name = "A"},
		{document = `{ sessionStatus { sessionId } }`},
		{document = `{ __schema { types { name } } }`},
		{document = `{ x: metadata { nodeCount } x: nodes(offset:0,limit:1) { index } }`},
		{document = `{ x: nodes(offset:0,limit:1) { index } x: nodes(offset:1,limit:1) { index } }`},
		{document = `{ nodes(offset:0,offset:1,limit:1) { index } }`},
		{document = `{ nodes(offset:-1,limit:1) { index } }`},
		{document = `query A { metadata { nodeCount } } query A { metadata { nodeCount } }`, operation_name = "A"},
		{document = `{ metadata { nodeCount } } query B { metadata { nodeCount } }`, operation_name = "B"},
		{document = `query A { metadata { nodeCount } } query B { metadata { nodeCount } }`},
		{document = `query A { metadata { nodeCount } }`, operation_name = "B"},
		{document = `{ metadata { nodeCount } }`, variables = `{"a":1,"a":2}`},
		{document = `{ metadata { nodeCount } }`, variables = `{"a":{"b":1,"\u0062":2}}`},
		{document = `{ metadata { nodeCount } }`, variables = `{"a":[[[[[[[[[[[[[1]]]]]]]]]]]]]}`},
		{document = `{ metadata { nodeCount }`},
		{document = ``},
	}
	for request, i in refused {
		text, outcome, _, dispatches := run(t, target, request)
		testing.expectf(t, outcome != .Data, "request %d returned data: %s", i, text)
		testing.expectf(t, dispatches == 0, "request %d dispatched %d times", i, dispatches)
		testing.expectf(t, !strings.contains(text, "CANARY") && !strings.contains(text, path), "request %d leaked", i)
	}

	short := `{ metadata { nodeCount } }`
	at_limit := strings.concatenate({short, strings.repeat(" ", 8192 - len(short), context.temp_allocator)}, context.temp_allocator)
	_, outcome, _, _ := run(t, target, {document = at_limit})
	testing.expect_value(t, outcome, gql.Outcome.Data)
	_, _, code, dispatches := run(t, target, {document = strings.concatenate({at_limit, " "}, context.temp_allocator)})
	testing.expect_value(t, code, gql.Error_Code.Resource_Limit)
	testing.expect_value(t, dispatches, 0)
	_, _, code, dispatches = run(t, target, {document = strings.repeat(" ", 40000, context.temp_allocator)})
	testing.expect_value(t, code, gql.Error_Code.Resource_Limit)
	testing.expect_value(t, dispatches, 0)

	eight := `{a:metadata{nodeCount} b:metadata{nodeCount} c:metadata{nodeCount} d:metadata{nodeCount} e:metadata{nodeCount} f:metadata{nodeCount} g:metadata{nodeCount} h:metadata{nodeCount}}`
	_, outcome, _, dispatches = run(t, target, {document = eight})
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, dispatches, 8)
	nine := strings.concatenate({eight[:len(eight) - 1], " i:metadata{nodeCount}}"}, context.temp_allocator)
	_, _, code, dispatches = run(t, target, {document = nine})
	testing.expect_value(t, code, gql.Error_Code.Resource_Limit)
	testing.expect_value(t, dispatches, 0)
}

@(test)
runtime_status_reads_once :: proc(t: ^testing.T) {
	fake := Fake{status = {session_id = 7, revision = 3}, ok = true}
	text, outcome, _, dispatches := run(t, fake_target(&fake), {document = STATUS})
	testing.expect_value(t, text, `{"data":{"sessionStatus":{"sessionId":"7","revision":"3","terminal":null}}}`)
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, dispatches, 1)
	testing.expect_value(t, fake.calls, 1)

	fake = {status = {session_id = 7, revision = 4, terminal = true, cause = "step_limit"}, ok = true}
	nested := `query Q { sessionStatus { sessionId sessionId terminal { cause } terminal { cause } } }`
	text, _, _, _ = run(t, fake_target(&fake), {document = nested, operation_name = "Q"})
	testing.expect_value(t, text, `{"data":{"sessionStatus":{"sessionId":"7","terminal":{"cause":"step_limit"}}}}`)
	testing.expect_value(t, fake.calls, 1)

	fake = {ok = false}
	text, outcome, _, _ = run(t, fake_target(&fake), {document = STATUS})
	testing.expect_value(t, outcome, gql.Outcome.Failed)
	testing.expect(t, strings.contains(text, `"data":null`) && strings.contains(text, "RESOLVER"), text)
	testing.expect(t, !strings.contains(text, "CANARY"), text)
	testing.expect_value(t, fake.calls, 1)
}

@(test)
runtime_rejections_read_nothing :: proc(t: ^testing.T) {
	refused := []string {
		`mutation { sessionStatus { sessionId } }`,
		`{ metadata { nodeCount } }`,
		`{ a: sessionStatus { sessionId } }`,
		`{ sessionStatus { id: sessionId } }`,
		`{ a: sessionStatus { sessionId } b: sessionStatus { revision } }`,
		`{ sessionStatus { sessionId } sessionStatus { sessionId } }`,
		`{ sessionStatus { sessionId } ...F } fragment F on Query { sessionStatus { sessionId } }`,
		`{ sessionStatus @skip(if: true) { sessionId } }`,
		`{ sessionStatus(id: 8) { sessionId } }`,
	}
	for document, i in refused {
		fake := Fake{status = {session_id = 7, revision = 3}, ok = true}
		text, outcome, _, dispatches := run(t, fake_target(&fake), {document = document})
		testing.expectf(t, outcome != .Data, "document %d returned data: %s", i, text)
		testing.expectf(t, fake.calls == 0 && dispatches == 0, "document %d read", i)
	}
}

@(test)
one_attempt_per_call :: proc(t: ^testing.T) {
	fake := Fake{status = {session_id = 7, revision = 3}, ok = true}
	call: Call
	testing.expect_value(t, call_open(&call, fake_target(&fake), context.allocator), Local_Error.None)
	// A refused first attempt is still the only attempt.
	first, err := call_submit(&call, {document = `{ metadata { nodeCount } }`})
	testing.expect_value(t, err, Local_Error.None)
	gql.destroy_response(&first, context.allocator)
	_, again := call_submit(&call, {document = STATUS})
	testing.expect_value(t, again, Local_Error.Attempt_Spent)
	call_close(&call)
	call_close(&call)
	_, after := call_submit(&call, {document = STATUS})
	testing.expect_value(t, after, Local_Error.Attempt_Spent)
	testing.expect_value(t, call_observe(&call).phase, flowapi.Phase.Closed)
	testing.expect_value(t, fake.calls, 0)

	// A failed read spends the attempt too. Re-entry reads nothing more.
	failing := Fake{}
	broken: Call
	testing.expect_value(t, call_open(&broken, fake_target(&failing), context.allocator), Local_Error.None)
	defer call_close(&broken)
	failed, failed_err := call_submit(&broken, {document = STATUS})
	testing.expect_value(t, failed_err, Local_Error.None)
	testing.expect_value(t, failed.outcome, gql.Outcome.Failed)
	gql.destroy_response(&failed, context.allocator)
	_, reentry := call_submit(&broken, {document = STATUS})
	testing.expect_value(t, reentry, Local_Error.Attempt_Spent)
	testing.expect_value(t, failing.calls, 1)
	testing.expect_value(t, call_observe(&broken).dispatches, 1)

	dir, path := fixture(t, WORKFLOW)
	defer os.remove_all(dir)
	file: Call
	testing.expect_value(t, call_open(&file, File_Target{path = path}, context.allocator), Local_Error.None)
	// A local service holds no credential, so no header can authenticate to it.
	zeros := strings.concatenate({"Bearer ", strings.repeat("\x00", flowapi.TOKEN_BYTES, context.temp_allocator)}, context.temp_allocator)
	headers := []transport.Header{{"Authorization", zeros}}
	body := `{"query":"{ metadata { nodeCount } }"}`
	_, status := flowapi.service_execute(file.file, headers, transmute([]u8)body, context.allocator)
	testing.expect_value(t, status, flowapi.Exec_Status.Unauthenticated)
	response, ferr := call_submit(&file, {document = `{ metadata { nodeCount } }`})
	testing.expect_value(t, ferr, Local_Error.None)
	testing.expect_value(t, call_observe(&file).admitted, true)
	gql.destroy_response(&response, context.allocator)
	call_close(&file)
	testing.expect_value(t, call_observe(&file).phase, flowapi.Phase.Closed)
	testing.expect_value(t, call_observe(&file).attempts, u64(1))
}

@(test)
targets_and_requests_fail_closed :: proc(t: ^testing.T) {
	fake := Fake{status = {session_id = 7, revision = 3}, ok = true}
	expect :: proc(t: ^testing.T, target: Target, request: Request, want: Local_Error, loc := #caller_location) {
		response, err := execute_graphql_document(target, request, context.allocator)
		testing.expect_value(t, err, want, loc = loc)
		testing.expect_value(t, len(response.body), 0, loc = loc)
		gql.destroy_response(&response, context.allocator)
	}
	ok := Request{document = STATUS}
	expect(t, nil, ok, .Invalid_Target)
	expect(t, Runtime_Target{root = "/s", session_id = 7}, ok, .Invalid_Target)
	expect(t, Runtime_Target{root = "/s", read = fake_read, read_ctx = &fake}, ok, .Invalid_Target)
	expect(t, Runtime_Target{session_id = 7, read = fake_read, read_ctx = &fake}, ok, .Invalid_Target)
	expect(t, fake_target(&fake), {document = STATUS, operation_name = ""}, .Invalid_Request)
	expect(t, fake_target(&fake), {document = "\xff"}, .Invalid_Request)
	expect(t, fake_target(&fake), {document = STATUS, variables = `[]`}, .Invalid_Request)
	expect(t, fake_target(&fake), {document = STATUS, variables = `{},"operationName":"B"`}, .Invalid_Request)
	testing.expect_value(t, fake.calls, 0)

	expect(t, File_Target{path = ""}, ok, .Invalid_Target)
	expect(t, File_Target{path = "/nonexistent/CANARY"}, ok, .Input_Unavailable)
	dir, path := fixture(t, `{"id":"w","nodes":[],"steps":[]}`)
	defer os.remove_all(dir)
	expect(t, File_Target{path = path}, ok, .Input_Rejected)
}

@(test)
sdl_matches_each_mounted_profile :: proc(t: ^testing.T) {
	FILE_SDL :: `type Query {
  metadata: Metadata!
  nodes(offset: Int!, limit: Int!): [Node!]!
  steps(offset: Int!, limit: Int!): [Step!]!
  dependencies(offset: Int!, limit: Int!): [Dependency!]!
  diagnostics(offset: Int!, limit: Int!): [Diagnostic!]!
}

type Metadata {
  nodeCount: Int!
  stepCount: Int!
  dependencyCount: Int!
  diagnosticCount: Int!
  entryStep: Int!
  revision: String!
  instance: String!
  maxIssues: Int!
}

type Node {
  index: Int!
  stepCount: Int!
}

type Step {
  index: Int!
  nodeIndex: Int!
}

type Dependency {
  fromStep: Int!
  toStep: Int!
}

type Diagnostic {
  code: String!
  stepIndex: Int!
}`
	RUNTIME_SDL :: `type Query {
  sessionStatus: SessionStatus!
}

type SessionStatus {
  sessionId: String!
  revision: String!
  terminal: SessionTerminal
}

type SessionTerminal {
  cause: String!
}`
	file, ferr := profile_sdl(.File, context.allocator)
	testing.expect_value(t, ferr, Local_Error.None)
	testing.expect_value(t, file, FILE_SDL)
	destroy_sdl(&file, context.allocator)
	runtime, rerr := profile_sdl(.Runtime, context.allocator)
	testing.expect_value(t, rerr, Local_Error.None)
	testing.expect_value(t, runtime, RUNTIME_SDL)
	destroy_sdl(&runtime, context.allocator)

	// Reachable JSON object scalars print once by name. Unreached ones do not.
	SCALAR_SDL :: `type Query {
  workflow(definition: JSONObject!): Workflow
  metadata: [MetadataObject!]!
}

scalar JSONObject

scalar MetadataObject

type Workflow {
  definition: JSONObject!
  extra: JSONObject
}`
	fields := [?]gql.Field_Def{{name = "definition", type = gql.ty_nn("JSONObject")}, {name = "extra", type = gql.ty("JSONObject")}}
	args := [?]gql.Input_Field{{name = "definition", type = gql.ty_nn("JSONObject")}}
	types := [?]gql.Type_Def{
		{name = "JSONObject", kind = .JSON_Object},
		{name = "MetadataObject", kind = .JSON_Object},
		{name = "UnusedObject", kind = .JSON_Object},
		{name = "Workflow", kind = .Object, fields = fields[:]},
	}
	queries := [?]gql.Root{
		{name = "workflow", args = args[:], result = gql.ty("Workflow"), resolve = unused_resolve},
		{name = "metadata", result = gql.ty_nn_list_nn_items("MetadataObject"), resolve = unused_resolve},
	}
	schema := gql.Schema{types = types[:], queries = queries[:]}
	_, mounted := gql.mount(schema, unused_authorize, nil, gql.default_limits())
	testing.expect_value(t, mounted, gql.Config_Error.None)
	scalars, serr := schema_sdl(schema, context.allocator)
	testing.expect_value(t, serr, Local_Error.None)
	testing.expect_value(t, scalars, SCALAR_SDL)
	destroy_sdl(&scalars, context.allocator)

	// The pinned mount refuses a scalar that declares members.
	types[0].fields = fields[:]
	_, refused := gql.mount(schema, unused_authorize, nil, gql.default_limits())
	testing.expect_value(t, refused, gql.Config_Error.Bad_Type_Ref)
}

// Mount requires both callbacks. SDL derivation calls neither.
@(private = "file")
unused_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	return .Deny
}

@(private = "file")
unused_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	return {}, .Failed
}

@(private = "file")
Tracker :: struct {
	backing:              mem.Allocator,
	fail_at, count, live: int,
}

@(private = "file")
tracker_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := cast(^Tracker)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		s.count += 1
		if s.fail_at > 0 && s.count >= s.fail_at { return nil, .Out_Of_Memory }
	}
	b, err := s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
	if err == nil {
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed: s.live += 1
		case .Free:                     s.live -= 1
		}
	}
	return b, err
}

@(test)
allocation_failure_and_expired_inputs :: proc(t: ^testing.T) {
	dir, path := fixture(t, WORKFLOW)
	defer os.remove_all(dir)
	fake := Fake{status = {session_id = 7, revision = 3, terminal = true, cause = "step_limit"}, ok = true}
	for profile in Profile {
		target: Target = File_Target{path = path}
		document := `{ metadata { nodeCount } }`
		if profile == .Runtime {
			target = fake_target(&fake)
			document = STATUS
		}
		done := false
		for at in 1 ..= 600 {
			tracker := Tracker{backing = context.allocator, fail_at = at}
			allocator := mem.Allocator{tracker_proc, &tracker}
			response, err := execute_graphql_document(target, {document = document, operation_name = nil}, allocator)
			done = err == .None && response.outcome == .Data
			if err == .None { gql.destroy_response(&response, allocator) }
			testing.expectf(t, tracker.live == 0, "%v leaked at %d", profile, at)
			if done { break }
		}
		testing.expectf(t, done, "%v never succeeded", profile)
	}

	// SDL derivation unwinds the same way and owns its text.
	for profile in Profile {
		done := false
		for at in 1 ..= 16 {
			tracker := Tracker{backing = context.allocator, fail_at = at}
			allocator := mem.Allocator{tracker_proc, &tracker}
			text, err := profile_sdl(profile, allocator)
			done = err == .None
			if done {
				testing.expectf(t, strings.has_prefix(text, "type Query {"), "%v SDL at %d", profile, at)
				destroy_sdl(&text, allocator)
			} else {
				testing.expect_value(t, err, Local_Error.Out_Of_Memory)
				testing.expect_value(t, text, "")
			}
			testing.expectf(t, tracker.live == 0, "%v SDL leaked at %d", profile, at)
			if done { break }
		}
		testing.expectf(t, done, "%v SDL never succeeded", profile)
	}

	// The response outlives every borrowed input.
	owned_path := strings.clone(path)
	owned_document := strings.clone(`query A($o:Int!){ nodes(offset:$o,limit:1){index} }`)
	owned_name := strings.clone("A")
	owned_variables := strings.clone(`{"o":2}`)
	response, err := execute_graphql_document(File_Target{path = owned_path}, {owned_document, owned_name, owned_variables}, context.allocator)
	for text in ([]string{owned_path, owned_document, owned_name, owned_variables}) {
		mem.set(raw_data(text), 'Z', len(text))
		delete(text)
	}
	testing.expect_value(t, err, Local_Error.None)
	testing.expect_value(t, string(response.body), `{"data":{"nodes":[{"index":2}]}}`)
	gql.destroy_response(&response, context.allocator)
}
