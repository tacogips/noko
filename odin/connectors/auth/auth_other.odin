#+build !darwin
// Other platforms have no credential store yet.
package connector_auth

Store :: struct {
	dir:  i32,
	open: bool,
}

open :: proc(root: string, create: bool) -> (Store, Status) {
	return {dir = -1}, .Unsupported
}

close :: proc(s: ^Store) {}

put :: proc(s: ^Store, service, account: string, g: Grant, expect: Maybe(u64) = nil, observed: Maybe(Observed) = nil, admission: Admission = {}) -> (u64, Status) {
	return 0, .Unsupported
}

inspect :: proc(s: ^Store, service, account: string, allocator := context.allocator, include_policy := false) -> (Summary, Status) {
	return {}, .Unsupported
}

summary_destroy :: proc(s: ^Summary, allocator := context.allocator) {}

list :: proc(s: ^Store, service: string, allocator := context.allocator) -> ([]string, Status) {
	return nil, .Unsupported
}

accounts_destroy :: proc(accounts: []string, allocator := context.allocator) {}

delete_account :: proc(s: ^Store, service, account: string) -> Status {
	return .Unsupported
}

revoke :: proc(s: ^Store, service, account: string, remote: Revoke_Proc, ctx: rawptr, keep_on_failure := false, observed: Maybe(Observed) = nil, rejected_notice: proc(ctx: rawptr) = nil, policy_binding: Maybe(Policy_Binding) = nil, admission: Admission = {}) -> Status {
	return .Unsupported
}

acquire :: proc(s: ^Store, a: Acquire) -> (Lease, Status) {
	return {}, .Unsupported
}

acquire_with_summary :: proc(s: ^Store, a: Acquire, allocator := context.allocator) -> (Lease, Summary, Status) {
	return {}, {}, .Unsupported
}

inspect_indexed :: proc(s: ^Store, service, account, subject: string, allocator := context.allocator) -> (Summary, Status) {
	return {}, .Unsupported
}
