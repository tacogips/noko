package connector_google

import "core:strings"
import auth "../auth"
import service_policy "../googleservice/policy"
import service_spec "../googleservice/spec"

// The role is nonsecret metadata in the same atomic record as the login.
// Auth's observed put publishes both under the account lock. Refresh preserves
// subject and login. Replacement and deletion therefore invalidate the binding.
@(private)
profile_subject :: proc(access: Access) -> string {
	#partial switch access {
	case .Reader: return "google-service:reader"
	case .Writer: return "google-service:writer"
	case .Deleter: return "google-service:deleter"
	case .Admin: return "google-service:admin"
	}
	return ""
}

@(private)
profile_need :: proc(subject, scopes: string) -> (Need, bool) {
	if !strings.has_prefix(subject, "google-service:") {return {}, false}
	need, parsed := need_parse(subject)
	if !parsed || need.service != .Google_Service || subject != profile_subject(need.access) {
		return {}, false
	}
	wanted, ok := scopes_for(need)
	return need, ok && scopes == wanted[0]
}

@(private)
profile_role :: proc(access: Access) -> service_spec.Role {
	#partial switch access {
	case .Reader: return .Reader
	case .Writer: return .Writer
	case .Deleter: return .Deleter
	case .Admin: return .Admin
	}
	return .Invalid
}

// Returns the binding for this exact role. The ordinary scope-based lease
// refuses all Service roles. The bound lease below rechecks the login under
// auth's acquisition lock before a token is returned or refreshed.
service_binding :: proc(env: ^Env, account: string, role: service_spec.Role) -> (service_policy.Binding, bool) {
	if env == nil || env.store == nil || !auth.valid_name(account) {return {}, false}
	subject := service_subject(role)
	if subject == "" {return {}, false}
	sum, st := auth.inspect_indexed(env.store, SERVICE, account, subject)
	defer auth.summary_destroy(&sum)
	need, valid := profile_need(sum.subject, sum.scopes)
	if st != .Ok || !valid || sum.state != .Active || sum.login == {} ||
	   sum.generation == 0 || profile_role(need.access) != role {
		return {}, false
	}
	return {account, ([16]u8)(sum.login), role, sum.generation}, true
}

service_lease :: proc(env: ^Env, binding: service_policy.Binding, rejected: u64 = 0) -> (auth.Lease, Status) {
	live, ok := service_binding(env, binding.account, binding.role)
	if !ok || live != binding {return {}, .Scope_Missing}
	env.detail, env.code = .Ok, .None
	a := acquisition(env, binding.account, rejected)
	a.bound = auth.Login(binding.login)
	a.indexed_subject = service_subject(binding.role)
	// lifetime: auth.acquire reads the role before it returns.
	role := binding.role
	a.allows_ctx = &role
	a.allows = proc(ctx: rawptr, scopes: string) -> bool {
		return scopes == service_policy.scope((^service_spec.Role)(ctx)^)
	}
	got, st := auth.acquire(env.store, a)
	if st == .Conflict {return {}, .Replaced}
	return got, status_of_acquire(env, st)
}

@(private)
service_subject :: proc(role: service_spec.Role) -> string {
	switch role {
	case .Reader: return profile_subject(.Reader)
	case .Writer: return profile_subject(.Writer)
	case .Deleter: return profile_subject(.Deleter)
	case .Admin: return profile_subject(.Admin)
	case .Invalid: return ""
	}
	return ""
}

is_policy_service :: proc "contextless" (service: Service) -> bool {
	return service == .Document_OCR || service == .Storage
}

policy_subject :: proc "contextless" (need: Need) -> string {
	if need.service == .Storage && need.access == .Reader {return "google-storage:reader"}
	if need.service != .Document_OCR {return ""}
	#partial switch need.access {
	case .Reader: return "google-document-ocr:reader"
	case .Writer: return "google-document-ocr:writer"
	case .Deleter: return "google-document-ocr:deleter"
	}
	return ""
}

policy_scope :: proc(need: Need) -> string {
	if policy_subject(need) == "" {return ""}
	scopes, valid := scopes_for(need)
	return scopes[0] if valid else ""
}
