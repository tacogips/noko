#+build darwin
#+test
package main

import "core:testing"
import fp "../../flowplan"
import rh "../../runhost"

@(test)
social_workflow_cli_refuses_preview_overrides_and_wrong_arms :: proc(t: ^testing.T) {
	code, claimed := social_workflow_preview({"campaigns.status.update", "--plan"}, .TikTok_Business)
	testing.expect(t, code == 0 && !claimed)
	for args in ([][]string{
		{"campaigns.status.update", "--plan", "--snapshot=not-a-token"},
		{"campaigns.status.update", "--plan", "--snapshot", "01010101010101010101010101010101/social/3",
		 "--step", "selected", "--account", "bw", "--grant", "campaigns.status.update", "--status", "DISABLE"},
		{"campaigns.status.update", "--plan", "--snapshot", "01010101010101010101010101010101/social/3",
		 "--step", "selected", "--account", "bw", "--grant", "campaigns.status.update", "--allow-paid", "--allow-paid"},
	}) {
		exit, owned := social_workflow_preview(args, .TikTok_Business)
		testing.expect(t, owned && exit == 2)
	}

	view := fp.Native_View(fp.TikTok_Business_View{})
	grant := rh.Service_Grant(rh.X_Grant{})
	identity, bound := service_workflow_bind(nil, .TikTok_Business, view, &grant, {}, true)
	testing.expect(t, !bound && identity == {})
	job := rh.Native_Dispatch{op = .TikTok_Business, view = view}
	out: [128]u8
	n, result := service_workflow_run(nil, &job, out[:], context.allocator)
	testing.expect(t, n == 0 && result == .Refused && out == {})
}
