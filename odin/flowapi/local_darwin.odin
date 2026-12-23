#+build darwin
package flowapi

// Local execution over the mounted service. The mount is in memory only. There
// is no listener, no token and no header. One service serves one request
// through the same Session transitions as the loopback host.

import "core:mem"
import gql "../../vendor/odin-graphql/graphql"
import fg "../flowgraph"

Local_Open_Error :: enum u8 {
	None,
	Path,
	Io,
	Limit,
	Rejected,
	Out_Of_Memory,
	Internal,
}

// Open the strict `workflow serve --once --file` snapshot of one granted file
// with no agent check. Close the result with local_close and the same
// allocator semantics as service_destroy.
local_open :: proc(path: string, a: mem.Allocator) -> (Service, Local_Open_Error) {
	if !fg.valid_path_arg(path) || len(path) > fg.MAX_PATH_BYTES { return nil, .Path }
	input, n, st := read_input(path, a)
	switch st {
	case .Ok:
	case .Io:            return nil, .Io
	case .Limit:         return nil, .Limit
	case .Out_Of_Memory: return nil, .Out_Of_Memory
	}
	defer {
		mem.zero_explicit(raw_data(input), n)
		delete(input, a)
	}
	detail: fg.Detail
	s, cerr, _ := create_service(input[:n], nil, Create_Options{strict = true}, &detail, a)
	switch cerr {
	case .None:
	case .Rejected:                     return nil, .Rejected
	case .Out_Of_Memory:                return nil, .Out_Of_Memory
	case .Bad_Token, .Mismatch, .Mount: return nil, .Internal
	}
	im := impl_of(s)
	im.local = true
	session_init(&im.session, 1)
	ok := session_prepare(&im.session, true) &&
		session_bind(&im.session, true) &&
		session_begin(&im.session) &&
		session_identify(&im.session, true)
	if !ok {
		service_destroy(&s)
		return nil, .Internal
	}
	return s, .None
}

// Execute one JSON envelope as the private principal of a local service. The
// caller destroys an Ok response once with `a`.
local_submit :: proc(s: Service, body: []u8, a: mem.Allocator) -> (gql.Response, Exec_Status) {
	if s == nil { return {}, .Invalid }
	im := impl_of(s)
	if !im.local { return {}, .Invalid }
	r, err := gql.execute_json(&im.server, rawptr(&im.principal), body, im.limits, a)
	switch err {
	case .None:           return r, .Ok
	case .Out_Of_Memory:  return {}, .Out_Of_Memory
	case .Invalid_Limits: return {}, .Invalid
	}
	return {}, .Invalid
}

// A copy of the local session for observation.
local_session :: proc(s: Service) -> Session {
	if s == nil { return {} }
	return impl_of(s).session
}

// Finish, stop and release in order, then destroy. Safe on a nil slot.
local_close :: proc(slot: ^Service) {
	if slot == nil || slot^ == nil { return }
	im := impl_of(slot^)
	if im.local {
		_ = session_finish(&im.session, true)
		_ = session_stop(&im.session)
		for session_release(&im.session) {}
	}
	service_destroy(slot)
}

// Read one local query source with the workflow input safeguards, bounded by
// the request body budget. The caller deletes `buf` once with `a`.
read_local_source :: proc(path: string, a: mem.Allocator) -> (buf: []u8, n: int, st: Input_Status) {
	if !fg.valid_path_arg(path) { return nil, 0, .Io }
	return read_bounded(path, service_limits().body_bytes, a)
}
