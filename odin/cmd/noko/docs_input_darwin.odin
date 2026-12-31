#+build darwin
package main

import "core:mem"
import office "../../connectors/googledocs"
import transport "../../connectors/transport"

@(private)
docs_bytes_destroy :: proc(bytes: []u8, a: mem.Allocator) {
	if len(bytes) != 0 {mem.zero_explicit(raw_data(bytes), len(bytes))}
	delete(bytes, a)
}

// The typed caller has already matched the declared path against the grant.
@(private)
office_open_input :: proc(path, digest: string, limit: u64, live: transport.Live_Admission,
                          a: mem.Allocator) -> (office.Saved_Input, office.Status) {
	if path == "" {return {}, .Ok if digest == "" else .Invalid_Argument}
	admission := live
	if admission.allowed == nil {admission.allowed = office_input_active}
	return office.saved_input_open(path, path, digest, limit, admission, a)
}

@(private)
office_input_active :: proc(_: rawptr) -> bool {return true}

@(private)
office_input_view :: proc(handle: ^office.Saved_Input) -> office.Inputs {
	bytes, identity := office.saved_input_bytes(handle)
	return {bytes = bytes, input = identity}
}
