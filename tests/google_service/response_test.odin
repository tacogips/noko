package google_service_consumer

import "core:testing"
import wire "../../odin/connectors/googleservice/wire"

@(test)
response_status :: proc(t: ^testing.T) {
	testing.expect_value(t, wire.service_state(200, `{"state":"DISABLED"}`), wire.Response_Status.Disabled)
	testing.expect_value(t, wire.service_state(200, `{"state":"ENABLED"}`), wire.Response_Status.Ready)
	testing.expect_value(t, wire.service_state(200, `{"state":"ENABLED","st\u0061te":"DISABLED"}`), wire.Response_Status.Invalid)
	testing.expect_value(t, wire.service_state(200, `{"state":false}`), wire.Response_Status.Invalid)
	testing.expect_value(t, wire.service_state(429, `{"state":"DISABLED"}`), wire.Response_Status.Throttled)
	testing.expect_value(t, wire.service_state(503, `{"state":"DISABLED"}`), wire.Response_Status.Provider_Failure)
	testing.expect_value(t, wire.service_state(403, `{"error":{"status":"RESOURCE_EXHAUSTED"}}`), wire.Response_Status.Throttled)
	testing.expect_value(t, wire.service_state(403, `{"error":{"status":"PERMISSION_DENIED","message":"synthetic-canary"}}`), wire.Response_Status.Denied)
	name := "projects/p1/operations/job"
	testing.expect_value(t, wire.operation_status(`{"name":"projects/p1/operations/job"}`, name), wire.Operation_Status.Pending)
	testing.expect_value(t, wire.operation_status(`{"done":true,"response":{}}`, name), wire.Operation_Status.Invalid)
	testing.expect_value(t, wire.operation_status(`{"name":"projects/p1/operations/job","done":true,"response":{}}`, name), wire.Operation_Status.Succeeded)
	testing.expect_value(t, wire.operation_status(`{"name":"projects/p1/operations/job","done":true,"error":{}}`, name), wire.Operation_Status.Failed)
}

@(test)
billing_fingerprint :: proc(t: ^testing.T) {
	a := `{"name":"projects/p1/billingInfo","projectId":"p1","billingEnabled":true,"billingAccountName":"billingAccounts/b1","meta":{"z":2,"a":1}}`
	b := `{"meta":{"a":1,"z":2},"billingAccountName":"billingAccounts/b1","billingEnabled":true,"projectId":"p1","name":"projects/p1/billingInfo"}`
	info, first, ok := wire.billing_info(a, "p1", nil)
	testing.expect(t, ok && info.enabled)
	testing.expect_value(t, string(info.account[:info.account_len]), "b1")
	_, second, reordered := wire.billing_info(b, "p1", nil)
	testing.expect(t, reordered && first == second)
	_, _, wrong := wire.billing_info(a, "p2", nil)
	testing.expect(t, !wrong)
	_, _, reflected := wire.billing_info(a, "p1", {"b1"})
	testing.expect(t, !reflected)
}

@(test)
redacted_resource_reads :: proc(t: ^testing.T) {
	a := `{"name":"projects/123/locations/global/keys/k1","keyString":"secret-value","displayName":"ignore","restrictions":{"apiTargets":[{"service":"api.example"}]}}`
	out: [512]u8
	result, ok := wire.key_result(a, "123", "k1", {"secret-value"}, out[:])
	testing.expect(t, ok)
	testing.expect_value(t, result, "{\"name\":\"projects/123/locations/global/keys/k1\",\"apiTargets\":[{\"service\":\"api.example\"}]}\n")
	_, reflected := wire.key_result(a, "123", "k1", {"api.example"}, out[:])
	testing.expect(t, !reflected)
	_, parent_mismatch := wire.key_result(a, "124", "k1", nil, out[:])
	testing.expect(t, !parent_mismatch)
	_, short := wire.key_result(a, "123", "k1", nil, out[:10])
	testing.expect(t, !short)
	project, matched := wire.project_result(`{"name":"projects/123","projectId":"p1","state":"ACTIVE","labels":{"ignored":"secret-value"}}`,
	                                       "p1", {"secret-value"}, out[:])
	testing.expect(t, matched)
	testing.expect_value(t, project, "{\"name\":\"projects/123\",\"projectId\":\"p1\",\"state\":\"ACTIVE\"}\n")
}

@(test)
listing_projections :: proc(t: ^testing.T) {
	out: [512]u8
	b := wire.Buffer{data = out[:]}
	first := `{"projects":[{"name":"projects/123","projectId":"p1","state":"ACTIVE","displayName":"ignored"}],"nextPageToken":"next"}`
	n, token, accepted := wire.append_listing(.Projects_List, first, "", 0, nil, &b)
	testing.expect(t, accepted && n == 1)
	testing.expect_value(t, string(token.bytes[:token.length]), "next")
	at := b.used
	_, _, bad := wire.append_listing(.Projects_List, `{"projects":[{"name":"projects/125","projectId":"p2","state":"ACTIVE"},false]}`,
	                                "", n, nil, &b)
	testing.expect(t, !bad)
	testing.expect_value(t, b.used, at)
	_, _, accepted = wire.append_listing(.Projects_List, `{"projects":[{"name":"projects/126","projectId":"p2","state":"DELETE_REQUESTED"}]}`,
	                                     "", n, nil, &b)
	testing.expect(t, accepted)
	testing.expect_value(t, string(out[:b.used]),
	    `{"name":"projects/123","projectId":"p1","state":"ACTIVE"},{"name":"projects/126","projectId":"p2","state":"DELETE_REQUESTED"}`)
	service: wire.Buffer = {data = out[:]}
	_, _, accepted = wire.append_listing(.Services_List, `{"services":[{"name":"projects/123/services/api.example","state":"DISABLED","config":{}}]}`,
	                                     "123", 0, nil, &service)
	testing.expect(t, accepted)
	_, _, accepted = wire.append_listing(.Services_List, `{"services":[{"name":"projects/124/services/api.example","state":"DISABLED"}]}`,
	                                     "123", 1, nil, &service)
	testing.expect(t, !accepted)
}

@(test)
iam_result_is_requested_subset :: proc(t: ^testing.T) {
	out: [256]u8
	requested := [?]string{"resourcemanager.projects.get", "resourcemanager.projects.delete"}
	result, ok := wire.permissions_result(`{"permissions":["resourcemanager.projects.get"]}`, requested[:], nil, out[:])
	testing.expect(t, ok)
	testing.expect_value(t, result, `{"permissions":["resourcemanager.projects.get"]}` + "\n")
	for invalid in ([?]string{
		`{"permissions":["unrequested"]}`,
		`{"permissions":["resourcemanager.projects.get","resourcemanager.projects.get"]}`,
		`{"permissions":null}`,
	}) {
		_, accepted := wire.permissions_result(invalid, requested[:], nil, out[:])
		testing.expect(t, !accepted)
	}
}
