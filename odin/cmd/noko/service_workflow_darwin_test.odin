#+build darwin
#+test
package main

import "core:testing"
import fp "../../flowplan"
import rh "../../runhost"

@(test)
service_workflow_router_refuses_corrupt_arms_before_family_access :: proc(t: ^testing.T) {
	cfg: Public_Workflow_Config
	view := fp.Resend_View{}
	rights := rh.Service_Grant(rh.DocumentOCR_Grant{})
	for op in ([2]fp.Native_Op{.Resend, .Public_Page}) {
		identity, bound := public_workflow_identity(&cfg, op, view)
		testing.expect(t, !bound && identity == {})
		identity, bound = service_workflow_bind(nil, op, view, &rights, {}, false)
		testing.expect(t, !bound && identity == {})
	}
	grant := rh.Native_Grant{service = rights}
	work := rh.Native_Dispatch{op = .Public_Page, view = fp.Public_Page_View{}, grant = &grant}
	buf: [64]u8
	n, result := public_workflow_run(&cfg, &work, buf[:], context.allocator)
	testing.expect(t, n == 0 && result == .Refused && buf == {})
	work.op, work.view = .Resend, view
	n, result = service_workflow_run(nil, &work, buf[:], context.allocator)
	testing.expect(t, n == 0 && result == .Refused && buf == {})
}
