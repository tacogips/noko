// Pure admission predicates shared by a future host's acquisition, refresh,
// send and publication guards. Only the host can observe the live binding.
package google_service_policy

import "../spec"

Binding :: struct {
	account: string,
	login: [16]u8,
	role: spec.Role,
	generation: u64,
}

READ_SCOPE :: "https://www.googleapis.com/auth/cloud-platform.read-only"
WRITE_SCOPE :: "https://www.googleapis.com/auth/cloud-platform"

scope :: proc(role: spec.Role) -> string {
	switch role {
	case .Invalid: return ""
	case .Reader: return READ_SCOPE
	case .Writer, .Deleter, .Admin: return WRITE_SCOPE
	}
	return ""
}

// An omitted refresh scope inherits the held one. A present scope must
// exactly match, including when Google returns an empty scope.
refresh_scope_ok :: proc(role: spec.Role, held: string, returned: Maybe(string)) -> bool {
	expected := scope(role)
	if expected == "" || held != expected {return false}
	if reflected, present := returned.(string); present {return reflected == expected}
	return true
}

admitted :: proc(id: spec.ID, grant, account: string, admitted_binding, live: Binding, cancelled: bool, now, deadline: i64) -> bool {
	row := spec.get(id)
	return row.id != .Invalid && grant == row.grant && spec.account_name(account) &&
	       account == live.account && row.role == live.role && live.login != {} &&
	       live.generation != 0 && live == admitted_binding && !cancelled &&
	       now >= 0 && now < deadline
}
