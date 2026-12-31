package connector_transport

import "../secret"

// The callback checks the open destination directory before sending and
// immediately before the exclusive rename.
Save_Admission :: struct {
	ctx: rawptr,
	allowed: proc(rawptr, i32) -> bool,
}

// Stream one anonymous response directly into a pinned, private staging
// directory. Compare the complete byte count before the exclusive rename.
signed_download :: proc(c: ^Client, origin: string, target: secret.Secret, expected: u64,
                        limits: Limits, live: Live_Admission, stop: ^Cancel, path: string,
                        destination: Save_Admission) -> (Save_Result, Failure) {
	if destination.allowed == nil || !admission_live(live) {return .Failed, {code = .Cancelled}}
	part: Part
	if !part_create(&part, path, admission = destination) {return .Failed, {code = .File}}
	defer part_abort(&part)
	if !destination.allowed(destination.ctx, part.dir) {return .Failed, {code = .File}}
	rsp, fault := signed_run(c, origin, target, limits, live, stop, part.fd)
	defer response_destroy(&rsp)
	if fault.code != .None {return .Failed, fault}
	if rsp.status != 200 || rsp.count != expected {return .Failed, {code = .Protocol, status = rsp.status}}
	if is_cancelled(stop) || !admission_live(live) {return .Failed, {code = .Cancelled}}
	return part_commit(&part, admission = destination), {}
}
