package dedicated_cases

import "core:crypto/cert_store"
import "core:mem"
import tr "../../../odin/connectors/transport"

@(private)
NAMES :: [2]string{"oauth2.googleapis.com", "docs.googleapis.com"}

@(private)
PORTS :: [2]u16{1, 65535}

exercise :: proc() -> bool {
	roots, other_roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	cert_store.init(&other_roots)
	defer cert_store.destroy(&other_roots)
	// lifetime: the roots and both stationary peers outlive all opens and closes.
	peer, other: tr.Dedicated_Peer(2)
	if !constructor_refusals(&peer, &roots) ||
	   !tr.dedicated_pair(&peer, NAMES, PORTS, &roots) ||
	   !tr.dedicated_pair(&other, NAMES, {22001, 22002}, &other_roots) {
		return false
	}
	if tr.dedicated_pair(&peer, NAMES, {22001, 22002}, &other_roots) ||
	   !open_pair(&peer, &roots, PORTS) ||
	   !open_pair(&other, &other_roots, {22001, 22002}) ||
	   !opener_refusals(&peer) {
		return false
	}
	return uppercase_refusal(&roots, {"OAuth2.googleapis.com", NAMES[1]}, 0) &&
	       uppercase_refusal(&roots, {NAMES[0], "Docs.googleapis.com"}, 1)
}

@(private)
constructor_refusals :: proc(peer: ^tr.Dedicated_Peer(2), roots: ^cert_store.Store) -> bool {
	return !tr.dedicated_pair(nil, NAMES, PORTS, roots) &&
	       !tr.dedicated_pair(peer, NAMES, PORTS, nil) &&
	       !tr.dedicated_pair(peer, {NAMES[0], NAMES[0]}, PORTS, roots) &&
	       !tr.dedicated_pair(peer, {NAMES[0], ""}, PORTS, roots) &&
	       !tr.dedicated_pair(peer, NAMES, {0, PORTS[1]}, roots) &&
	       !tr.dedicated_pair(peer, NAMES, {PORTS[0], 0}, roots) &&
	       mem.check_zero_ptr(peer, size_of(peer^))
}

@(private)
opener_refusals :: proc(peer: ^tr.Dedicated_Peer(2)) -> bool {
	hosts := [1]string{NAMES[0]}
	wrong := [1]string{"wrong.invalid"}
	both := NAMES
	client: tr.Client
	defer if client.ready {tr.client_close(&client)}
	zero: tr.Dedicated_Peer(2)
	// Negative control only. The original remains live, but the prefix
	// in this shallow copy is foreign to its own grant storage.
	copied := peer^
	a := context.allocator
	nil_peer: ^tr.Dedicated_Peer(2)
	if tr.dedicated_open(nil_peer, &client, hosts[:], a) != .Invalid_Request ||
	   tr.dedicated_open(&zero, &client, hosts[:], a) != .Invalid_Request ||
	   tr.dedicated_open(&copied, &client, hosts[:], a) != .Invalid_Request ||
	   tr.dedicated_open(peer, nil, hosts[:], a) != .Invalid_Request ||
	   tr.dedicated_open(peer, &client, nil, a) != .Invalid_Request ||
	   tr.dedicated_open(peer, &client, both[:], a) != .Invalid_Request ||
	   tr.dedicated_open(peer, &client, wrong[:], a) != .Invalid_Request {
		return false
	}

	// Inspect one inconsistency at a time before opening any client.
	kind := peer.kind
	peer.kind = .Invalid
	bad_kind := tr.dedicated_open(peer, &client, hosts[:], a)
	peer.kind = kind
	if bad_kind != .Invalid_Request {return false}
	roots := peer.setup.roots
	peer.setup.roots = nil
	bad_roots := tr.dedicated_open(peer, &client, hosts[:], a)
	peer.setup.roots = roots
	if bad_roots != .Invalid_Request {return false}
	peer.setup.grants = peer.grants[:1]
	bad_count := tr.dedicated_open(peer, &client, hosts[:], a)
	peer.setup.grants = peer.grants[:]
	if bad_count != .Invalid_Request {return false}
	resolver := peer.setup.resolve
	peer.setup.resolve = proc(_: rawptr, _: string, _: []tr.Address) -> int {return 0}
	bad_resolver := tr.dedicated_open(peer, &client, hosts[:], a)
	peer.setup.resolve = resolver
	if bad_resolver != .Invalid_Request {return false}
	peer.setup.ctx = peer
	bad_context := tr.dedicated_open(peer, &client, hosts[:], a)
	peer.setup.ctx = nil
	if bad_context != .Invalid_Request {return false}
	peer.setup.first_write_admitted = proc(_: rawptr) {}
	bad_hook := tr.dedicated_open(peer, &client, hosts[:], a)
	peer.setup.first_write_admitted = nil
	if bad_hook != .Invalid_Request {return false}

	grant := peer.grants[1]
	peer.grants[1].host = NAMES[0]
	bad_name := tr.dedicated_open(peer, &client, hosts[:], a)
	peer.grants[1] = grant
	if bad_name != .Invalid_Request {return false}
	peer.grants[1].port = 0
	bad_port := tr.dedicated_open(peer, &client, hosts[:], a)
	peer.grants[1] = grant
	if bad_port != .Invalid_Request {return false}
	peer.grants[1].plain = true
	bad_plain := tr.dedicated_open(peer, &client, hosts[:], a)
	peer.grants[1] = grant
	if bad_plain != .Invalid_Request {return false}
	peer.grants[1].address = {127, 0, 0, 2}
	bad_address := tr.dedicated_open(peer, &client, hosts[:], a)
	peer.grants[1] = grant
	return bad_address == .Invalid_Request && client_zero(&client)
}

@(private)
open_pair :: proc(peer: ^tr.Dedicated_Peer(2), roots: ^cert_store.Store, ports: [2]u16) -> bool {
	oauth_hosts := [1]string{NAMES[0]}
	api_hosts := [1]string{NAMES[1]}
	// lifetime: both clients are closed before this allocator state leaves scope.
	state := Allocation_State{backing = context.allocator, fail_at = 1}
	a := mem.Allocator{counting_allocator, &state}
	oauth, api: tr.Client
	defer {
		if api.ready {tr.client_close(&api)}
		if oauth.ready {tr.client_close(&oauth)}
	}
	if tr.dedicated_open(peer, &oauth, oauth_hosts[:], a) != .None ||
	   tr.dedicated_open(peer, &api, api_hosts[:], a) != .None || state.calls != 0 {
		return false
	}
	if tr.dedicated_open(peer, &oauth, api_hosts[:], context.allocator) != .Invalid_Request ||
	   !options_match(&oauth, peer, oauth_hosts[:], a) ||
	   !options_match(&api, peer, api_hosts[:], a) {
		return false
	}
	setup := oauth.options.test
	if setup == nil || setup.roots != roots || setup.ctx != nil || setup.sleep != nil ||
	   setup.wall != nil || setup.dialed != nil || setup.first_write_admitted != nil ||
	   setup.resolve == nil || len(setup.grants) != 2 ||
	   raw_data(setup.grants) != &peer.grants[0] {
		return false
	}
	expected_names := NAMES
	for g, i in setup.grants {
		if g.host != expected_names[i] || g.port != ports[i] || g.plain || g.address != ([4]u8{127, 0, 0, 1}) {
			return false
		}
	}
	out: [2]tr.Address
	if setup.resolve(setup.ctx, "ungranted.invalid", out[:]) != 1 ||
	   out[0] != tr.ipv4(127, 0, 0, 1) || tr.address_public(out[0]) ||
	   out[1] != {} || setup.resolve(setup.ctx, "ungranted.invalid", nil) != 0 {
		return false
	}
	if !request_refusals(&oauth, &state) {return false}
	tr.client_close(&api)
	if !client_zero(&api) || !options_match(&oauth, peer, oauth_hosts[:], a) {return false}
	tr.client_close(&oauth)
	return client_zero(&oauth)
}

@(private)
options_match :: proc(c: ^tr.Client, peer: ^tr.Dedicated_Peer(2), hosts: []string, a: mem.Allocator) -> bool {
	return c.ready && raw_data(c.options.hosts) == raw_data(hosts) && len(c.options.hosts) == 1 &&
	       !c.options.any_host && c.options.endpoint == nil && c.options.test == &peer.setup &&
	       c.wipe.backing == a && c.allocator.procedure != nil && c.allocator.data == &c.wipe
}

@(private)
client_zero :: proc(c: ^tr.Client) -> bool {
	return !c.ready && c.options.hosts == nil && !c.options.any_host && c.options.test == nil &&
	       c.options.endpoint == nil && c.allocator == {} && c.wipe.backing == {}
}

@(private)
uppercase_refusal :: proc(roots: ^cert_store.Store, names: [2]string, bad: int) -> bool {
	peer: tr.Dedicated_Peer(2)
	if !tr.dedicated_pair(&peer, names, PORTS, roots) {return false}
	hosts := names
	clients: [2]tr.Client
	attempts := 0
	rejected := false
	for _, i in names {
		attempts += 1
		if tr.dedicated_open(&peer, &clients[i], hosts[i:i+1], context.allocator) != .None {
			rejected = client_zero(&clients[i])
			break
		}
	}
	// Observe the successful first open on the second-open failure path.
	first_ready := clients[0].ready
	second_ready := clients[1].ready
	for &c in clients {
		if c.ready {tr.client_close(&c)}
	}
	return rejected && attempts == bad + 1 && first_ready == (bad == 1) && !second_ready &&
	       client_zero(&clients[0]) && client_zero(&clients[1])
}

@(private)
Allocation_State :: struct {
	backing: mem.Allocator,
	fail_at, calls: int,
}

@(private)
counting_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                           old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	state := (^Allocation_State)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		state.calls += 1
		if state.calls == state.fail_at {return nil, .Out_Of_Memory}
	}
	return state.backing.procedure(state.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private)
request_refusals :: proc(client: ^tr.Client, state: ^Allocation_State) -> bool {
	cancel: tr.Cancel
	tr.cancel(&cancel)
	request := tr.Request{method = .GET, url = "https://oauth2.googleapis.com/", cancel = &cancel}
	response, result := tr.perform(client, request)
	tr.response_destroy(&response)
	if result.code != .Cancelled || result.delivery != .Not_Sent || state.calls != 0 {return false}
	request.url = "https://docs.googleapis.com/"
	response, result = tr.perform(client, request)
	tr.response_destroy(&response)
	if result.code != .Host_Refused || result.delivery != .Not_Sent || state.calls != 0 {return false}

	// Allow entry, then refuse the hop before it can allocate request
	// headers or dial. Sweep the real request-context allocation through
	// failure and success using the backing allocator passed to open.
	request.url = "https://oauth2.googleapis.com/"
	request.cancel = nil
	checks := 0
	request.admission = {&checks, proc(raw: rawptr) -> bool {
		count := (^int)(raw)
		count^ += 1
		return count^ == 1
	}}
	for fail_at in 1 ..= 2 {
		state.fail_at, state.calls, checks = fail_at, 0, 0
		response, result = tr.perform(client, request)
		tr.response_destroy(&response)
		expected := tr.Code.Memory if fail_at == 1 else tr.Code.Cancelled
		if result.code != expected || result.delivery != .Not_Sent ||
		   state.calls != 1 || checks != fail_at {return false}
	}
	return true
}
