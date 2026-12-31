#+test
package main

import "core:encoding/json"
import "core:mem"
import "core:testing"

// Counts and refuses every request for temporary memory.
@(private = "file")
Counted :: struct {
	requests: int,
}

@(private = "file")
counted_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
	location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		(^Counted)(data).requests += 1
		return nil, .Out_Of_Memory
	}
	return nil, .Mode_Not_Implemented
}

@(test)
authority_formatting_uses_no_temporary_memory :: proc(t: ^testing.T) {
	Case :: struct {
		inp:    string,
		status: int,
		code:   string,
	}
	// Expected by hand from web.qnt for port 8080 and generation 1.
	cases := [?]Case {
		{`{"op":"request","method":"GET","path":"/healthz","hostPort":8080,"token":-1,"announced":0,"mounted":false,"navigation":false}`,
			200, "health"},
		{`{"op":"request","method":"POST","path":"/api/v1/auth/status","hostPort":8080,"token":1,"announced":0,"mounted":false,"navigation":false}`,
			503, "service_unavailable"},
		{`{"op":"request","method":"POST","path":"/api/v1/auth/status","hostPort":8080,"token":2,"announced":0,"mounted":false,"navigation":false}`,
			403, "invalid_csrf"},
		{`{"op":"request","method":"GET","path":"/healthz","hostPort":8081,"token":-1,"announced":0,"mounted":false,"navigation":false}`,
			403, "invalid_host"},
		{`{"op":"request","method":"GET","path":"/healthz","hostPort":8081,"token":1,"announced":0,"mounted":false,"navigation":false}`,
			403, "invalid_host"},
		{`{"op":"request","method":"GET","path":"/","hostPort":8080,"token":-1,"announced":0,"mounted":true,"navigation":false}`,
			404, "not_found"},
		{`{"op":"request","method":"GET","path":"/","hostPort":8080,"token":-1,"announced":0,"mounted":true,"navigation":true}`,
			200, "console_html"},
		{`{"op":"request","method":"GET","path":"/","hostPort":8080,"token":-1,"announced":1,"mounted":true,"navigation":true}`,
			413, "body_too_large"},
		{`{"op":"stream","method":"GET","path":"/api/v1/auth/status","hostPort":0,"accumulated":65535,"announced":1}`, 0, ""},
		{`{"op":"stream","method":"GET","path":"/api/v1/auth/status","hostPort":0,"accumulated":65536,"announced":1}`, 413, "body_too_large"},
		{`{"op":"stream","method":"GET","path":"/","hostPort":8080,"accumulated":0,"announced":0}`, 0, ""},
		{`{"op":"stream","method":"GET","path":"/","hostPort":8080,"accumulated":0,"announced":1}`, 413, "body_too_large"},
	}
	run := Runner{phase = "bound", port = 8080, generation = 1}
	for k in cases {
		value, err := json.parse_string(k.inp, json.DEFAULT_SPECIFICATION, true, context.allocator)
		if !testing.expect(t, err == .None, k.inp) {
			json.destroy_value(value, context.allocator)
			return
		}
		counted: Counted
		{
			context.temp_allocator = {counted_proc, &counted}
			step(&run, value.(json.Object))
		}
		testing.expectf(t, counted.requests == 0, "%s asked for temporary memory %d times", k.inp, counted.requests)
		testing.expectf(t, run.status == k.status && run.code == k.code, "%s -> %d %s", k.inp, run.status, run.code)
		json.destroy_value(value, context.allocator)
	}
}

@(test)
authority_buffers_hold_any_port :: proc(t: ^testing.T) {
	authority: Authority
	headers, count := request_headers(&authority, min(int), 1, false)
	testing.expect_value(t, count, 4)
	testing.expect_value(t, headers[0].value, "127.0.0.1:-9223372036854775808")
	testing.expect_value(t, headers[1].value, "http://127.0.0.1:-9223372036854775808")
}
