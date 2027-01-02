#+test
package flowapi

import "core:mem"
import "core:strings"
import "core:testing"
import gql "../../vendor/odin-graphql/graphql"

@(private="file")
Consolidate_Seen :: struct { calls: int, activate: bool, count: int }

@(private="file")
seen_apply :: proc(host, principal: rawptr, request: ^Consolidate_Request, arena: mem.Allocator) -> Consolidate_Reply {
 seen := cast(^Consolidate_Seen)host
 seen.calls += 1
 seen.activate = request.activate
 seen.count = request.count
 reply := Consolidate_Reply{count = request.count+1}
 reply.entries[0] = {workflow_id = "merged", origin_id = "o0", revision = "r0", active = request.activate}
 for target, i in request.targets[:request.count] {
  reply.entries[i+1] = {workflow_id = target.workflow_id, origin_id = target.origin_id, revision = "r", active = false}
 }
 return reply
}

@(private="file")
GOOD_INPUT :: `{sources:[{workflowId:\"a\",scope:USER,originId:\"oa\"},{workflowId:\"b\",scope:USER,originId:\"ob\"}],replacement:{kind:MANAGED_REFERENCE,value:\"h\"},retireMode:DEACTIVATE,request:\"k\"}`

@(private="file")
consolidate_body :: proc(seen: ^Consolidate_Seen, granted: bool, body: string) -> (string, gql.Outcome) {
 principal := 1
 response, ok := consolidate_execute(&principal, granted, transmute([]byte)body, service_limits(), seen, seen_apply)
 if !ok { return "", .Rejected }
 defer gql.destroy_response(&response, context.allocator)
 text, _ := strings.clone(string(response.body), context.temp_allocator)
 return text, response.outcome
}

@(test)
consolidate_admission_runs_the_host_once :: proc(t: ^testing.T) {
 seen: Consolidate_Seen
 body := strings.concatenate({`{"query":"mutation { x: consolidateWorkflows(input:`, GOOD_INPUT, `) { accepted overwritten w: workflow { workflowId activationState } retiredWorkflows { workflowId originId activationState definitionRevision } errors { code } } }"}`}, context.temp_allocator)
 text, outcome := consolidate_body(&seen, true, body)
 testing.expect(t, outcome == .Data && seen.calls == 1 && seen.activate && seen.count == 2)
 testing.expect(t, strings.contains(text, `"w":{"workflowId":"merged","activationState":"ACTIVE"}`))
 testing.expect(t, strings.contains(text, `"activationState":"DEACTIVATED"`))
}

@(test)
consolidate_request_key_is_optional :: proc(t: ^testing.T) {
 seen: Consolidate_Seen
 input, _ := strings.replace(GOOD_INPUT, `,request:\"k\"`, ``, 1, context.temp_allocator)
 body := strings.concatenate({`{"query":"mutation { consolidateWorkflows(input:`, input, `) { accepted } }"}`}, context.temp_allocator)
 text, outcome := consolidate_body(&seen, true, body)
 testing.expect(t, outcome == .Data && seen.calls == 1 && strings.contains(text, `"accepted":true`))
}

@(test)
consolidate_admission_refuses_before_the_host :: proc(t: ^testing.T) {
 one := strings.concatenate({`consolidateWorkflows(input:`, GOOD_INPUT, `) { accepted }`}, context.temp_allocator)
 rejected := [?]string{
  strings.concatenate({`{"query":"mutation { a: `, one, ` b: `, one, ` }"}`}, context.temp_allocator),
  strings.concatenate({`{"query":"mutation M { `, one, ` } mutation N { `, one, ` }","operationName":"M"}`}, context.temp_allocator),
  strings.concatenate({`{"query":"mutation { `, one, ` deleteMutableWorkflow { accepted } }"}`}, context.temp_allocator),
  strings.concatenate({`{"query":"mutation { consolidateWorkflows(input:`, GOOD_INPUT, `) { accepted unknown } }"}`}, context.temp_allocator),
  `{"query":"{ consolidationBoundary }"}`,
  `{"query":"mutation { catalogDelete { bytes } }"}`,
 }
 seen: Consolidate_Seen
 for body in rejected {
  _, outcome := consolidate_body(&seen, true, body)
  testing.expect(t, outcome != .Data)
 }
 good := strings.concatenate({`{"query":"mutation { `, one, ` }"}`}, context.temp_allocator)
 _, without := consolidate_body(&seen, false, good)
 testing.expect(t, without == .Rejected)
 skipped := strings.concatenate({`{"query":"mutation { consolidateWorkflows(input:`, GOOD_INPUT, `) @skip(if: true) { accepted } }"}`}, context.temp_allocator)
 _, _ = consolidate_body(&seen, true, skipped)
 testing.expect_value(t, seen.calls, 0)
}

@(test)
consolidate_domain_refusals_are_typed_data :: proc(t: ^testing.T) {
 Case :: struct { from, to, code: string }
 cases := [?]Case{
  {`retireMode:DEACTIVATE`, `retireMode:DELETE`, "INVALID_RETIRE_MODE"},
  {`kind:MANAGED_REFERENCE`, `kind:LOCAL_PATH`, "UNSUPPORTED_BUNDLE_REFERENCE"},
  {`scope:USER,originId:\"ob\"`, `originId:\"ob\"`, "INVALID_ORIGIN"},
  {`originId:\"ob\"`, `originId:\" \"`, "INVALID_ORIGIN"},
  {`workflowId:\"b\"`, `workflowId:\"a\"`, "INVALID_WORKFLOW"},
  {`,{workflowId:\"b\",scope:USER,originId:\"ob\"}`, ``, "INVALID_WORKFLOW"},
 }
 seen: Consolidate_Seen
 for item in cases {
  input, _ := strings.replace(GOOD_INPUT, item.from, item.to, 1, context.temp_allocator)
  body := strings.concatenate({`{"query":"mutation { consolidateWorkflows(input:`, input, `) { accepted workflow { workflowId } retiredWorkflows { workflowId } errors { code message } } }"}`}, context.temp_allocator)
  text, outcome := consolidate_body(&seen, true, body)
  testing.expect(t, outcome == .Data && strings.contains(text, `"accepted":false`) && strings.contains(text, `"workflow":null`) && strings.contains(text, item.code))
 }
 testing.expect_value(t, seen.calls, 0)
}

@(test)
consolidate_variables_and_response_budget :: proc(t: ^testing.T) {
 seen: Consolidate_Seen
 body := `{"query":"mutation($in: ConsolidateWorkflowsInput!) { consolidateWorkflows(input: $in) { accepted } }","variables":{"in":{"sources":[{"workflowId":"a","scope":"USER","originId":"oa"},{"workflowId":"b","scope":"USER","originId":"ob"}],"replacement":{"kind":"MANAGED_REFERENCE","value":"h"},"retireMode":"DEACTIVATE","activateReplacement":false,"request":"k"}}}`
 _, outcome := consolidate_body(&seen, true, body)
 testing.expect(t, outcome == .Data && seen.calls == 1 && !seen.activate)
 // A selection that cannot fit the worst reply is refused before the host.
 wide: strings.Builder
 strings.builder_init(&wide, context.temp_allocator)
 strings.write_string(&wide, `{"query":"mutation { consolidateWorkflows(input:`)
 strings.write_string(&wide, GOOD_INPUT)
 strings.write_string(&wide, `) { retiredWorkflows {`)
 // Long alias names keep the document small and the reply far over budget.
 padding := strings.repeat("x", 200, context.temp_allocator)
 for i in 0..<30 {
  strings.write_string(&wide, " f")
  strings.write_string(&wide, padding)
  strings.write_int(&wide, i)
  strings.write_string(&wide, ": originId")
 }
 strings.write_string(&wide, ` } } }"}`)
 before := seen.calls
 _, over := consolidate_body(&seen, true, strings.to_string(wide))
 testing.expect(t, over != .Data)
 testing.expect_value(t, seen.calls, before)
}
