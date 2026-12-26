#+build darwin
package main

// Reply reservation shared by the typed hosts. The pinned engine encodes every
// allowed outcome with a side-effect free probe resolver before any durable
// effect. Aliases, fragments, selection and size limits are therefore the
// engine's own. Nothing is projected after a mutation.

import "core:mem"
import tr "../../typedrun"
import gql "../../../vendor/odin-graphql/graphql"

// Remember every allocation failure until the host decides whether to dispatch.
// Check the latch before entering the owner even if the resolver returned data.
// The latch forwards each call. Either allocator can release a returned buffer.
// strict also remembers any other request for storage that returned none. An
// unsupported resize is one: the runtime allocates and copies instead, but an
// allocator that then refuses to release the old block fails the append, which
// drops the value.
Typed_Latch :: struct {
	backing: mem.Allocator,
	failed:  bool,
	strict:  bool,
}

@(private = "file")
typed_latch_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	latch := cast(^Typed_Latch)data
	bytes, err := latch.backing.procedure(latch.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if err == .Out_Of_Memory { latch.failed = true }
	if latch.strict && size > 0 {
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
			if err != nil || raw_data(bytes) == nil { latch.failed = true }
		}
	}
	return bytes, err
}

// latch must stay at a stable address while the allocator is in use.
typed_latch :: proc(latch: ^Typed_Latch, backing: mem.Allocator, strict := false) -> mem.Allocator {
	latch^ = {backing = backing, strict = strict}
	return mem.Allocator{procedure = typed_latch_proc, data = latch}
}

// One side-effect free execution. An engine error becomes INTERNAL.
typed_probe :: proc(mounted: ^gql.Server, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator, probe_calls: ^int) -> gql.Response {
	probe_calls^ = 0
	response, err := gql.execute_json(mounted, principal, body, limits, allocator)
	if err != .None { return gql.error_response(.Internal, allocator = allocator) }
	return response
}

// A probe answer is usable only as data from exactly one resolver entry.
typed_probe_ok :: proc(response: gql.Response, probe_calls: int) -> bool {
	return response.outcome == .Data && probe_calls == 1
}

typed_refusal :: proc(refusal: tr.Refusal, allocator: mem.Allocator) -> gql.Response {
	code: gql.Error_Code = .Internal
	switch refusal {
	case .None: code = .Internal
	case .Validation: code = .Validation
	case .Unsupported: code = .Unsupported
	case .Resolver: code = .Resolver
	}
	return gql.error_response(code, allocator = allocator)
}

// Move a reserved response out so the caller's release skips it.
typed_take :: proc(r: ^gql.Response) -> gql.Response {
	out := r^
	r^ = {}
	return out
}

typed_release :: proc(responses: []gql.Response, allocator: mem.Allocator) {
	for &r in responses {
		if r.body != nil { gql.destroy_response(&r, allocator) }
	}
}

// A field that was supplied with a value. Missing and null are both absent.
typed_present :: proc(object: gql.Value, name: string) -> (gql.Value, bool) {
	value, ok := gql.value_get(object, name)
	if !ok || value.kind == .Absent || value.kind == .Null { return {}, false }
	return value, true
}

// Copy fields into one arena object.
typed_object :: proc(arena: mem.Allocator, fields: ..gql.Field_Value) -> (gql.Value, bool) {
	out, err := make([]gql.Field_Value, len(fields), arena)
	if err != nil { return {}, false }
	copy(out, fields)
	return gql.v_obj(out), true
}
