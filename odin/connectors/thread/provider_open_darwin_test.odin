#+test
#+build darwin

package connector_thread

import "core:mem"
import "core:testing"
import "core:time"
import auth "../auth"
import secret "../secret"
import accounts "../socialauth"
import transport "../transport"

@(private)
Provider_Open_Probe :: struct {
	grant: [1]transport.Test_Grant,
	setup: transport.Test_Setup,
	expected_client: ^transport.Client,
	backing, received_allocator: mem.Allocator,
	opens, resolves, dials, writes: int,
	same_client, same_hosts, same_options: bool,
	active, cancel_after_open, expire_after_open: bool,
	deadline: ^time.Tick,
	error_before_open, error_after_open: transport.Code,
	open_result: transport.Code,
}

@(private)
provider_probe_allocate :: proc(user: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                                old_memory: rawptr, old_size: int,
                                loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	probe := (^Provider_Open_Probe)(user)
	return probe.backing.procedure(probe.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private)
provider_probe_active :: proc(user: rawptr) -> bool {
	return (^Provider_Open_Probe)(user).active
}

@(private)
provider_probe_open :: proc(user: rawptr, client: ^transport.Client, hosts: []string,
                            allocator: mem.Allocator) -> transport.Code {
	p := (^Provider_Open_Probe)(user)
	p.opens += 1
	p.same_client = client == p.expected_client
	p.same_hosts = len(hosts) == 1 && raw_data(hosts) == &private_hosts[0] && hosts[0] == "graph.threads.com"
	p.received_allocator = allocator
	if p.error_before_open != .None {return p.error_before_open}
	p.open_result = transport.client_open(client, {hosts = hosts, test = &p.setup}, allocator)
	if p.open_result != .None {return p.open_result}
	p.same_options = client.ready && client.options.test == &p.setup &&
	                 raw_data(client.options.hosts) == raw_data(hosts) && len(client.options.hosts) == 1 &&
	                 client.options.endpoint == nil && !client.options.any_host
	if p.cancel_after_open {p.active = false}
	if p.expire_after_open {p.deadline^ = time.tick_now()}
	return p.error_after_open
}

@(test)
provider_open_preserves_authority :: proc(t: ^testing.T) {
	probe := Provider_Open_Probe{active = true, backing = context.allocator}
	allocator := mem.Allocator{provider_probe_allocate, &probe}
	context.allocator = allocator
	probe.grant[0] = {host = "graph.threads.com", address = {127, 0, 0, 1}, port = 1}
	probe.setup = {
		grants = probe.grant[:], ctx = &probe,
		resolve = proc(user: rawptr, _: string, _: []transport.Address) -> int {
			(^Provider_Open_Probe)(user).resolves += 1
			return 0
		},
		dialed = proc(user: rawptr, _: transport.Address, _: u16) {
			(^Provider_Open_Probe)(user).dials += 1
		},
		first_write_admitted = proc(user: rawptr) {
			(^Provider_Open_Probe)(user).writes += 1
		},
	}
	opener := Provider_Opener{&probe, provider_probe_open}
	client: transport.Client
	defer transport.client_close(&client)
	probe.expected_client = &client
	testing.expect(t, provider_client_open(nil, &client, allocator) == .None, "nil opener uses the production route")
	testing.expect(t, client.ready && len(client.options.hosts) == 1 &&
	               raw_data(client.options.hosts) == &private_hosts[0] &&
	               private_hosts[0] == "graph.threads.com", "production uses the fixed host storage")
	testing.expect(t, client.options.test == nil && client.options.endpoint == nil &&
	               !client.options.any_host && probe.opens == 0, "production options are hosts only")
	transport.client_close(&client)

	testing.expect(t, provider_client_open(&opener, &client, allocator) == .None &&
	               probe.open_result == .None && probe.opens == 1, "binding opens exactly once")
	testing.expect(t, probe.same_client && probe.same_hosts, "binding receives the original client and host storage")
	testing.expect(t, probe.received_allocator.procedure == allocator.procedure &&
	               probe.received_allocator.data == allocator.data, "binding receives the exact allocator")
	testing.expect(t, probe.same_options && client.options.test == &probe.setup &&
	               len(probe.setup.grants) == 1 && raw_data(probe.setup.grants) == &probe.grant[0],
	               "client uses the binding's own setup and grant")
	transport.client_close(&client)

	for bad in ([?]Provider_Opener{{ctx = &probe}, {open = provider_probe_open}, {}}) {
		binding := bad
		testing.expect(t, provider_client_open(&binding, &client, allocator) == .Invalid_Request &&
		               !client.ready && probe.opens == 1, "incomplete bindings have no fallback")
	}
	provider := Provider_Context{
		gate = {ctx = &probe, active = provider_probe_active}, opener = &opener, verified_expiry = 41,
	}
	probe.deadline = &provider.gate.deadline
	path :: "/v1.0/debug_token"
	target :: path + "?input_token=fixture"
	Refusal :: struct {
		active, expired: bool,
		target: string,
		want: transport.Code,
	}
	for row in ([?]Refusal{
		{false, false, target, .Cancelled},
		{true, true, target, .Cancelled},
		{true, false, "/different?input_token=fixture", .Invalid_Request},
		{true, false, path, .Invalid_Request},
		{true, false, path + "?input_token=%00", .Invalid_Request},
	}) {
		probe.active = row.active
		provider.gate.deadline = time.tick_add(time.tick_now(), -time.Second if row.expired else 10*time.Second)
		reply, failure := provider_get(&provider, &client, path, row.target)
		defer transport.response_destroy(&reply)
		testing.expect(t, failure == (transport.Failure{code = row.want}) && reply.status == 0 &&
		               !client.ready && probe.opens == 1, "pre-open rejection has zero attempts")
	}
	probe.active = true
	provider.gate.deadline = time.tick_add(time.tick_now(), 10*time.Second)
	for invalid in ([?]transport.Test_Grant{
		{host = "graph.threads.com", address = {192, 0, 2, 1}, port = 1},
		{host = "graph.threads.com", address = {127, 0, 0, 1}},
	}) {
		probe.grant[0] = invalid
		before := probe.opens
		reply, failure := provider_get(&provider, &client, path, target)
		defer transport.response_destroy(&reply)
		testing.expect(t, failure == (transport.Failure{code = .Invalid_Request}) &&
		               reply.status == 0 && probe.opens == before + 1 && !client.ready,
		               "invalid grant is refused by transport without fallback")
	}
	probe.grant[0] = {host = "graph.threads.com", address = {127, 0, 0, 1}, port = 1}
	probe.error_before_open = .Memory
	{
		reply, failure := provider_get(&provider, &client, path, target)
		defer transport.response_destroy(&reply)
		testing.expect(t, failure == (transport.Failure{code = .Memory}) &&
		               reply.status == 0 && probe.opens == 4 && !client.ready,
		               "initializer error propagates without retry or fallback")
		testing.expect(t, probe.received_allocator.procedure == allocator.procedure &&
		               probe.received_allocator.data == allocator.data, "provider_get passes the caller's allocator")
	}

	probe.error_before_open = .None
	probe.error_after_open = .Unsupported
	{
		defer transport.client_close(&client)
		reply, failure := provider_get(&provider, &client, path, target)
		defer transport.response_destroy(&reply)
		testing.expect(t, failure == (transport.Failure{code = .Unsupported}) &&
		               reply.status == 0 && probe.open_result == .None && probe.opens == 5 &&
		               client.ready && client.options.test == &probe.setup, "failed partial open stays with the caller")
	}
	testing.expect(t, !client.ready && client.options.test == nil && client.allocator.procedure == nil,
	               "caller closed the partially opened client")

	token, made := secret.make_secret("fixture")
	if !testing.expect(t, made, "synthetic token") {return}
	defer secret.destroy(&token)
	provider.app, provider.client = token, "fixture-app"
	identity := accounts.Identity{"https://graph.threads.com", "100", provider.client, "threads_basic"}
	grant := auth.Grant{client_id = provider.client, access = token}
	result := auth.Refreshed{expires_at = 99}
	defer secret.destroy(&result.access)
	defer secret.destroy(&result.refresh_key)
	testing.expect(t, !provider_verify(&provider, identity, .Bearer, token, 100) &&
	               provider.verified_expiry == 41 && probe.opens == 6, "partial open cannot verify or publish expiry")
	testing.expect(t, provider_refresh(&provider, &grant, &result) == .Failed &&
	               result == (auth.Refreshed{expires_at = 99}) && probe.opens == 7,
	               "partial open cannot publish a refreshed grant")
	expiry, proven := verified_expiry(&provider, identity, token)
	testing.expect(t, !proven && expiry == 0 && provider.verified_expiry == 0 && probe.opens == 8,
	               "expiry lookup clears earlier expiry even when it fails")

	probe.error_after_open = .None
	for expire in ([2]bool{true, false}) {
		probe.expire_after_open, probe.cancel_after_open = expire, !expire
		provider.gate.deadline = time.tick_add(time.tick_now(), 10*time.Second)
		before := probe.opens
		defer transport.client_close(&client)
		reply, failure := provider_get(&provider, &client, path, target)
		defer transport.response_destroy(&reply)
		want := transport.Code.Timeout if expire else transport.Code.Cancelled
		testing.expect(t, failure == (transport.Failure{code = want}) && reply.status == 0 &&
		               client.ready && probe.opens == before + 1, "expired or revoked after open, before transport sends")
	}
	testing.expect(t, probe.resolves == 0 && probe.dials == 0 && probe.writes == 0,
	               "offline refusals never reach lookup, dial or write")
}
