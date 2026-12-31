#+build darwin
package main

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import fp "../../flowplan"
import rh "../../runhost"
import public "../../connectors/publicworkflow"
import secret "../../connectors/secret"
import transport "../../connectors/transport"

// These nonsecret local settings authorize the named account explicitly.
// Missing settings leave the authenticated provider unavailable.
@(private)
Public_Workflow_Config :: struct {
	model, account, policy, home_policy: string,
	approved: bit_set[fp.Public_Credential; u8],
	allocator: mem.Allocator,
	connector: rh.Native_Adapter,
	connector_boundary: rh.Google_Service_Boundary,
}

@(private)
public_workflow_adapter :: proc(cfg: ^Public_Workflow_Config) -> rh.Native_Adapter {
	a := context.allocator
	cfg.allocator = a
	cfg.home_policy = os.get_env(HOME_ASSISTANT_POLICY_ENV, a)
	cfg.model = os.get_env("NOKO_PUBLIC_SEARCH_MODEL", a)
	cfg.account = os.get_env("NOKO_PUBLIC_SEARCH_ACCOUNT", a)
	cfg.policy = os.get_env("NOKO_PUBLIC_SEARCH_POLICY_GENERATION", a)
	if cfg.model != "" && cfg.account != "" && cfg.policy != "" {
		handle := os.get_env("NOKO_PUBLIC_SEARCH_CREDENTIAL", a)
		defer delete(handle, a)
		for name, i in fp.PUBLIC_CREDENTIAL_NAMES {
			if handle == name {cfg.approved += {fp.Public_Credential(i)}}
		}
	}
	cfg.connector_boundary = {
		version = fp.PUBLIC_NATIVE_VERSION, accepts = connector_boundary_accepts,
		identity = connector_boundary_identity, dispatch = connector_native_run, cancel = public_workflow_cancel,
	}
	connector, ready := rh.google_service_adapter(&cfg.connector_boundary)
	if ready {cfg.connector = connector}
	return {
		version = fp.PUBLIC_NATIVE_VERSION, gmail = gmail_workflow_adapter(),
		services = service_workflow_adapter(), ctx = cfg, identity = public_workflow_identity,
		run = public_workflow_run, cancel = public_workflow_cancel, connector_approval = connector_native_approval,
	}
}

@(private)
public_workflow_config_release :: proc(cfg: ^Public_Workflow_Config) {
	if cfg.allocator.procedure == nil {return}
	delete(cfg.model, cfg.allocator)
	delete(cfg.account, cfg.allocator)
	delete(cfg.policy, cfg.allocator)
	delete(cfg.home_policy, cfg.allocator)
	cfg^ = {}
}

@(private)
public_workflow_identity :: proc(ctx: rawptr, op: fp.Native_Op, view: fp.Native_View) -> (id: [32]u8, ok: bool) {
	cfg := (^Public_Workflow_Config)(ctx)
	if cfg == nil {return {}, false}
	if fp.gmail_operation(op) || fp.native_service_operation(op) {return {}, false}
	#partial switch _ in view {
	case fp.Wrike_View, fp.Resend_View, fp.DocumentOCR_View, fp.Gmail_View,
	     fp.Docs_View, fp.Sheets_View, fp.Drive_View, fp.Calendar_View, fp.Gmail_Action_View: return {}, false
	case fp.Public_Search_View, fp.Public_Page_View, fp.Home_View, fp.Google_Service_View:
	case: return {}, false
	}
	if _, typed := view.(fp.Google_Service_View); typed {
		if op != .Google_Service || cfg.connector.identity == nil {return {}, false}
		return cfg.connector.identity(cfg.connector.ctx, op, view)
	}
	if home, typed := view.(fp.Home_View); typed {
		if !fp.native_home_matches(op, home.operation) {return {}, false}
		return home_workflow_identity(cfg.home_policy, home)
	}
	hash: sha2.Context_256
	sha2.init_256(&hash)
	tag := [1]u8{u8(op)}
	sha2.update(&hash, tag[:])
	if search, typed := view.(fp.Public_Search_View); typed {
		authenticated := false
		for p in search.providers {if p == .OpenRouter_Exa {authenticated = true}}
		if authenticated {
			names := fp.PUBLIC_CREDENTIAL_NAMES
			for text in ([4]string{cfg.account, cfg.model, cfg.policy, names[int(search.credential)]}) {
				if len(text) > 4096 {return {}, false}
				length := [2]u8{u8(len(text)>>8), u8(len(text))}
				sha2.update(&hash, length[:])
				sha2.update(&hash, transmute([]u8)text)
			}
			flag := [1]u8{u8(search.credential in cfg.approved)}
			sha2.update(&hash, flag[:])
		}
	}
	sha2.final(&hash, id[:])
	return id, true
}

@(private)
public_workflow_secret :: proc(ctx: rawptr, handle: fp.Public_Credential, a: mem.Allocator) -> secret.Secret {
	cfg := (^Public_Workflow_Config)(ctx)
	if handle not_in cfg.approved {return nil}
	names := fp.PUBLIC_CREDENTIAL_NAMES
	text, exists := os.lookup_env_alloc(names[int(handle)], a)
	if !exists {return nil}
	defer {
		if len(text) != 0 {mem.zero_explicit(raw_data(text), len(text))}
		delete(text, a)
	}
	if len(text) > 8192 || !secret.visible(text) {return nil}
	token, _ := secret.make_secret(text, a)
	return token
}

#assert(size_of(transport.Cancel) <= size_of(rh.Native_Cancel))
#assert(align_of(transport.Cancel) <= align_of(rh.Native_Cancel))

@(private)
public_workflow_cancel :: proc(ctx: rawptr, state: ^rh.Native_Cancel) {
	transport.cancel((^transport.Cancel)(state))
}

@(private)
public_workflow_live :: proc(ctx: rawptr) -> bool {
	job := (^rh.Native_Dispatch)(ctx)
	return job.live(job.live_ctx)
}

@(private)
public_workflow_host :: proc(ctx: rawptr, host: string) -> bool {
	return rh.native_host_allowed((^rh.Native_Dispatch)(ctx).grant, host)
}

@(private)
public_workflow_run :: proc(ctx: rawptr, job: ^rh.Native_Dispatch, out: []u8, a: mem.Allocator) -> (int, rh.Native_Result) {
	if job == nil || job.grant == nil || job.grant.service != nil ||
	   fp.native_service_operation(job.op) || job.live == nil || job.cancel == nil {return 0, .Refused}
	rights := public.Authority{job, public_workflow_live, public_workflow_host, (^transport.Cancel)(job.cancel), job.deadline}
	cfg := (^Public_Workflow_Config)(ctx)
	n: int
	code: public.Result
	#partial switch view in job.view {
	case fp.Gmail_View, fp.Wrike_View, fp.Resend_View, fp.DocumentOCR_View,
	     fp.Docs_View, fp.Sheets_View, fp.Drive_View, fp.Calendar_View, fp.Gmail_Action_View:
		return 0, .Refused
	case fp.Google_Service_View:
		if cfg == nil || cfg.connector.run == nil {return 0, .Refused}
		return cfg.connector.run(cfg.connector.ctx, job, out, a)
	case fp.Public_Search_View:
		if job.op != .Public_Search {return 0, .Refused}
		n, code = public.search(view, job.grant.providers, rights, {cfg, public_workflow_secret, cfg.model, cfg.approved}, out, a)
	case fp.Public_Page_View:
		if job.op != .Public_Page {return 0, .Refused}
		n, code = public.page(view, rights, out, a)
	case fp.Home_View:
		if !fp.native_home_matches(job.op, view.operation) || job.grant == nil ||
		   job.grant.home == {} || job.grant.home != view.grant_digest {return 0, .Refused}
		written, result := home_workflow_run(cfg.home_policy, job, view, out, a)
		switch result {
		case .Ok: return written, .Ok
		case .Stopped: return 0, .Stopped
		case .Failed: return 0, .Failed
		case .Lost: return 0, .Lost
		case .Refused: return 0, .Refused
		}
		return 0, .Refused
	case: return 0, .Refused
	}
	switch code {
	case .Ok: return n, .Ok
	case .Stopped: return 0, .Stopped
	case .Failed: return 0, .Failed
	}
	return 0, .Refused
}

@(private)
public_workflow_process_main :: proc(verb: string, tail: []string, completed: ^bool = nil) -> int {
	// lifetime: cfg outlives every worker through process_main's pool join.
	cfg: Public_Workflow_Config
	adapter := public_workflow_adapter(&cfg)
	defer public_workflow_config_release(&cfg)
	return rh.process_main(verb, tail, state_route_link(), adapter, completed)
}
