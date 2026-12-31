#+build darwin
package main

import "core:strings"
import fp "../../flowplan"
import rh "../../runhost"

// Static composition. Family implementations provide all three operations
// before their saved rows and CLI registration are enabled together.
@(private)
social_workflow_hooks :: proc() -> rh.Social_Workflow_Adapters {
	return {
		x = {x_workflow_preview, x_workflow_bind, x_workflow_run},
		youtube = {youtube_workflow_preview, youtube_workflow_bind, youtube_workflow_run},
		thread = {thread_workflow_preview, thread_workflow_bind, thread_workflow_run},
		instagram = {instagram_workflow_preview, instagram_workflow_bind, instagram_workflow_run},
		tiktokbusiness = {tiktokbusiness_workflow_preview, tiktokbusiness_workflow_bind, tiktokbusiness_workflow_run},
		googlemarketing = {googlemarketing_workflow_preview, googlemarketing_workflow_bind, googlemarketing_workflow_run},
		googleanalytics = {googleanalytics_workflow_preview, googleanalytics_workflow_bind, googleanalytics_workflow_run},
		metamarketing = {metamarketing_workflow_preview, metamarketing_workflow_bind, metamarketing_workflow_run},
	}
}

// The family route calls this after its static help handling and before any
// account, input or socket access. Return bool indicates ownership of argv.
@(private)
social_workflow_preview :: proc(args: []string, op: fp.Native_Op) -> (int, bool) {
	claimed := false
	for arg in args {
		flag, _, _ := strings.partition(arg, "=")
		if flag == "--snapshot" || flag == "--step" {
			claimed = true
			break
		}
	}
	if !claimed {return 0, false}
	req, ok := rh.native_social_preview_request(op, args)
	if !ok {return service_error("noko: connector: invalid saved preview options\n", 2), true}
	return with_service_step(req.snapshot, req.step, &req.grant, social_workflow_visit), true
}

@(private)
social_workflow_visit :: proc(ctx: rawptr, preview: rh.Native_Connector_Preview, op: fp.Native_Op, view: fp.Native_View) -> int {
	hooks := social_workflow_hooks()
	return rh.native_social_hooks_preview(&hooks, op, view, (^rh.Service_Grant)(ctx), preview)
}
