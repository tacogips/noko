package google_service_workflow_consumer

import "core:testing"
import "core:strings"
import spec "../../../odin/connectors/googleservice/spec"
import plan "../../../odin/flowplan"

@(test)
stored_native_admission :: proc(t: ^testing.T) {
	source := `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"},{"id":"p","kind":"native","native":{"op":"google-service.projects.list","account":"demo"}}],"steps":[{"id":"s","nodeId":"s"},{"id":"p","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"p"}}]}`
	pinned, diagnostic := plan.compile(transmute([]u8)source, nil, context.allocator)
	defer plan.release(&pinned)
	testing.expectf(t, diagnostic.code == .None, "google-service.projects.list returned %v/%v at byte %d",
	                diagnostic.phase, diagnostic.code, diagnostic.at.offset)
	tag, raw, known := plan.native(&pinned, 1)
	view, typed := raw.(plan.Google_Service_View)
	testing.expect(t, known && typed && tag == .Google_Service)
	testing.expect_value(t, view.operation, spec.ID.Projects_List)
	testing.expect_value(t, view.account, "demo")

	for native in ([]string{
		`"op":"google-service.projects.list","account":"demo","version":2`,
		`"op":"google-service.projects.list","account":"demo","account":"other"`,
		`"op":"google-service.services.list","account":"demo","project":"demo-project"`,
		`"op":"google-service.keys.get","account":"demo","project":"123","key":"k","token":"forbidden"`,
	}) {
		invalid, replaced := strings.replace_all(source, `"op":"google-service.projects.list","account":"demo"`,
		                                    native, context.temp_allocator)
		if !testing.expect(t, replaced) {return}
		rejected, why := plan.compile(transmute([]u8)invalid, nil, context.allocator)
		defer plan.release(&rejected)
		testing.expect(t, why.code != .None)
	}
}
