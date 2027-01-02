#+build darwin
package runhost

import "core:mem"
import fp "../flowplan"

// Host-owned and immutable until physical join. This closed typed table is
// supplied by the CLI or an independent offline host, never by a workflow.
Social_Workflow_Adapters :: struct {
	x: X_Workflow_Hooks,
	youtube: YouTube_Workflow_Hooks,
	thread: Thread_Workflow_Hooks,
	instagram: Instagram_Workflow_Hooks,
	tiktokbusiness: TikTok_Business_Workflow_Hooks,
	googlemarketing: Google_Marketing_Workflow_Hooks,
	googleanalytics: Google_Analytics_Workflow_Hooks,
	metamarketing: Meta_Marketing_Workflow_Hooks,
}

@(private)
social_hooks_complete :: proc(h: Social_Workflow_Hooks($View, $Grant)) -> bool {
	return h.preview != nil && h.bind != nil && h.run != nil
}

native_social_hooks_preview :: proc(h: ^Social_Workflow_Adapters, op: fp.Native_Op, view: fp.Native_View,
                                    grant: ^Service_Grant, preview: Native_Connector_Preview) -> int {
	if h == nil || !social_preview_valid(op, preview) || !native_social_grant_matches(grant, op, view, true) {return 3}
	copy_of_grant := grant^
	#partial switch v in view {
	case fp.X_View:
		if social_hooks_complete(h.x) {return h.x.preview(v, &copy_of_grant.(X_Grant), preview)}
	case fp.YouTube_View:
		if social_hooks_complete(h.youtube) {return h.youtube.preview(v, &copy_of_grant.(YouTube_Grant), preview)}
	case fp.Thread_View:
		if social_hooks_complete(h.thread) {return h.thread.preview(v, &copy_of_grant.(Thread_Grant), preview)}
	case fp.Instagram_View:
		if social_hooks_complete(h.instagram) {return h.instagram.preview(v, &copy_of_grant.(Instagram_Grant), preview)}
	case fp.TikTok_Business_View:
		if social_hooks_complete(h.tiktokbusiness) {return h.tiktokbusiness.preview(v, &copy_of_grant.(TikTok_Business_Grant), preview)}
	case fp.Google_Marketing_View:
		if social_hooks_complete(h.googlemarketing) {return h.googlemarketing.preview(v, &copy_of_grant.(Google_Marketing_Grant), preview)}
	case fp.Google_Analytics_View:
		if social_hooks_complete(h.googleanalytics) {return h.googleanalytics.preview(v, &copy_of_grant.(Google_Analytics_Grant), preview)}
	case fp.Meta_Marketing_View:
		if social_hooks_complete(h.metamarketing) {return h.metamarketing.preview(v, &copy_of_grant.(Meta_Marketing_Grant), preview)}
	}
	return 3
}

native_social_hooks_bind :: proc(h: ^Social_Workflow_Adapters, op: fp.Native_Op, view: fp.Native_View,
                                 grant: ^Service_Grant, preview: Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
	if h == nil || !social_preview_valid(op, preview) || !native_social_grant_matches(grant, op, view, false) {return {}, false}
	copy_of_grant := grant^
	binding: [32]u8
	ok := false
	#partial switch v in view {
	case fp.X_View:
		if social_hooks_complete(h.x) {binding, ok = h.x.bind(v, &copy_of_grant.(X_Grant), preview, fresh)}
	case fp.YouTube_View:
		if social_hooks_complete(h.youtube) {binding, ok = h.youtube.bind(v, &copy_of_grant.(YouTube_Grant), preview, fresh)}
	case fp.Thread_View:
		if social_hooks_complete(h.thread) {binding, ok = h.thread.bind(v, &copy_of_grant.(Thread_Grant), preview, fresh)}
	case fp.Instagram_View:
		if social_hooks_complete(h.instagram) {binding, ok = h.instagram.bind(v, &copy_of_grant.(Instagram_Grant), preview, fresh)}
	case fp.TikTok_Business_View:
		if social_hooks_complete(h.tiktokbusiness) {binding, ok = h.tiktokbusiness.bind(v, &copy_of_grant.(TikTok_Business_Grant), preview, fresh)}
	case fp.Google_Marketing_View:
		if social_hooks_complete(h.googlemarketing) {binding, ok = h.googlemarketing.bind(v, &copy_of_grant.(Google_Marketing_Grant), preview, fresh)}
	case fp.Google_Analytics_View:
		if social_hooks_complete(h.googleanalytics) {binding, ok = h.googleanalytics.bind(v, &copy_of_grant.(Google_Analytics_Grant), preview, fresh)}
	case fp.Meta_Marketing_View:
		if social_hooks_complete(h.metamarketing) {binding, ok = h.metamarketing.bind(v, &copy_of_grant.(Meta_Marketing_Grant), preview, fresh)}
	}
	if !ok || binding == {} || copy_of_grant != grant^ {return {}, false}
	return binding, true
}

native_social_hooks_run :: proc(h: ^Social_Workflow_Adapters, d: ^Native_Dispatch, out: []u8, a: mem.Allocator) -> (int, Native_Result) {
	if h == nil || len(out) == 0 || !native_service_dispatch_valid(d) {return 0, .Refused}
	if !d.active(d.live_ctx) {return 0, .Stopped}
	id, ok := native_social_hooks_bind(h, d.op, d.view, &d.grant.service, d.connector.preview, false)
	if !d.active(d.live_ctx) {return 0, .Stopped}
	if !ok || id != d.binding {return 0, .Refused}
	checked, grant := d^, d.grant^
	checked.grant = &grant
	#partial switch d.op {
	case .X:
		if social_hooks_complete(h.x) {return h.x.run(&checked, out, a)}
	case .YouTube:
		if social_hooks_complete(h.youtube) {return h.youtube.run(&checked, out, a)}
	case .Thread:
		if social_hooks_complete(h.thread) {return h.thread.run(&checked, out, a)}
	case .Instagram:
		if social_hooks_complete(h.instagram) {return h.instagram.run(&checked, out, a)}
	case .TikTok_Business:
		if social_hooks_complete(h.tiktokbusiness) {return h.tiktokbusiness.run(&checked, out, a)}
	case .Google_Marketing:
		if social_hooks_complete(h.googlemarketing) {return h.googlemarketing.run(&checked, out, a)}
	case .Google_Analytics:
		if social_hooks_complete(h.googleanalytics) {return h.googleanalytics.run(&checked, out, a)}
	case .Meta_Marketing:
		if social_hooks_complete(h.metamarketing) {return h.metamarketing.run(&checked, out, a)}
	}
	return 0, .Refused
}

native_social_adapter :: proc(h: ^Social_Workflow_Adapters) -> Native_Service_Adapter {
	if h == nil {return {}}
	return {
		ctx = h,
		bind = proc(ctx: rawptr, op: fp.Native_Op, view: fp.Native_View, grant: ^Service_Grant,
		            preview: Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
			return native_social_hooks_bind((^Social_Workflow_Adapters)(ctx), op, view, grant, preview, fresh)
		},
		run = proc(ctx: rawptr, d: ^Native_Dispatch, out: []u8, a: mem.Allocator) -> (int, Native_Result) {
			return native_social_hooks_run((^Social_Workflow_Adapters)(ctx), d, out, a)
		},
	}
}
