package google_service_workflow_consumer

import "core:testing"
import plan "../../../odin/flowplan"

@(test)
stored_native_admission :: proc(t: ^testing.T) {
	source := `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"},{"id":"p","kind":"native","native":{"op":"google-service.projects.list","account":"demo"}}],"steps":[{"id":"s","nodeId":"s"},{"id":"p","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"p"}}]}`
	pinned, diagnostic := plan.compile(transmute([]u8)source, nil, context.allocator)
	defer plan.release(&pinned)
	testing.expectf(t, diagnostic.code == .None, "google-service.projects.list returned %v/%v at byte %d",
	                diagnostic.phase, diagnostic.code, diagnostic.at.offset)
}
