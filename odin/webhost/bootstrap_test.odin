#+test
#+build darwin
package webhost

import "core:testing"
import lw "../localweb"
import wa "../webactions"

@(private = "file")
unused_write :: proc(user: rawptr, request: ^wa.Request, out: []u8) -> (status: int, body: string) {
	return 500, ""
}

@(test)
reported_capabilities_follow_the_live_mounts :: proc(t: ^testing.T) {
	host: Host
	testing.expect_value(t, lw.capabilities_of(reported_mounts(&host)), lw.Capabilities{.Workflows})

	host.writes.handle = unused_write
	reader := Editor{grant = {profile = "team"}}
	host.editor = &reader
	testing.expect_value(
		t,
		lw.capabilities_of(reported_mounts(&host)),
		lw.Capabilities{.Workflows, .Instance_Actions, .Workflow_Editor},
	)
	reader.grant.writable = true
	testing.expect(t, .Workflow_Editor_Write in lw.capabilities_of(reported_mounts(&host)))

	// Routes stay claimed without a live pool, but support is not advertised.
	host.workers.config = {enabled = true, writable = true}
	testing.expect(t, host_mounts(&host).workers)
	reported := lw.capabilities_of(reported_mounts(&host))
	testing.expect(t, .Workers not_in reported && .Workers_Write not_in reported)
}
