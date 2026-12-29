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
