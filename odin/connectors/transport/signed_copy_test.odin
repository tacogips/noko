#+test
package connector_transport

import "core:mem"
import "core:testing"
import secret "../secret"

@(private = "file")
Release_Probe :: struct {
	backing: mem.Allocator,
	block: rawptr,
	released: int,
	wiped: bool,
}

@(private = "file")
observe_release :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr,
                         old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	probe := (^Release_Probe)(data)
	if mode == .Free && old_memory != nil && old_memory == probe.block {
		probe.released = old_size
		probe.wiped = true
		for b in mem.byte_slice(old_memory, old_size) {
			if b != 0 {probe.wiped = false}
		}
	}
	return probe.backing.procedure(probe.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
signed_uri_is_erased_before_the_backing_allocator_receives_it :: proc(t: ^testing.T) {
	if !SUPPORTED {return}
	probe := Release_Probe{backing = context.allocator}
	client: Client
	if !testing.expect_value(t, client_open(&client, {hosts = {"fixture.test"}}, {observe_release, &probe}), Code.None) {return}
	defer client_close(&client)
	TARGET :: "/object?ticket=example"
	URL :: "https://fixture.test"
	token, made := secret.make_secret(TARGET)
	if !testing.expect(t, made) {return}
	defer secret.destroy(&token)
	scratch, ok := signed_uri_copy(&client, URL + "/", token)
	if !testing.expect(t, ok) {return}
	testing.expect(t, string(scratch) == URL + TARGET)
	probe.block = raw_data(scratch)
	delete(scratch, client.allocator)
	testing.expect_value(t, probe.released, len(URL + TARGET))
	testing.expect(t, probe.wiped)
	testing.expect(t, secret.expose(token) == TARGET)
}
