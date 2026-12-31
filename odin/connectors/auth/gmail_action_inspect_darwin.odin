#+build darwin
package connector_auth

import "core:sys/posix"

// Inspect the same sign-in as inspect, with the availability of refresh
// sampled from that record. No secret lease or refresh procedure is exposed.
gmail_action_inspect :: proc(s: ^Store, account: string) -> (Summary, bool, Status) {
	service :: "google"
	if !valid_name(account) {return {}, false, .Invalid}
	dir, st := service_dir(s, service, false)
	if st != .Ok {return {}, false, st}
	record, loaded := load(dir, service, account, context.allocator)
	defer record_destroy(&record)
	closed := posix.close(posix.FD(dir)) == .OK
	if loaded != .Ok {return {}, false, loaded}
	if !closed {return {}, false, .Unsafe}
	if admit_policy(service, nil, &record) != .Ok {return {}, false, .Conflict}
	summary, described := describe(&record, context.allocator)
	if described != .Ok {return {}, false, described}
	return summary, record.grant.refresh_key != nil, .Ok
}
