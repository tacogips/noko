package dedicated_cases

import "core:crypto/cert_store"
import "core:mem"
import tr "../../../odin/connectors/transport"

@(private)
OAUTH :: "oauth2.googleapis.com"
@(private)
API :: "us-documentai.googleapis.com"
@(private)
STORAGE :: "storage.googleapis.com"

exercise :: proc() -> bool {
	roots: [3]cert_store.Store
	for &root in roots {cert_store.init(&root)}
	defer for i := len(roots) - 1; i >= 0; i -= 1 {cert_store.destroy(&roots[i])}
	// lifetime: each root and stationary peer outlives all three clients.
	oauth, api, storage: tr.Dedicated_Peer(1)
	if !constructor_refusals(&roots[0]) ||
	   !tr.dedicated_single(&oauth, OAUTH, 1, &roots[0]) ||
	   !tr.dedicated_single(&api, API, 65535, &roots[1]) ||
	   !tr.dedicated_single(&storage, STORAGE, 22003, &roots[2]) {
		return false
	}
	return !tr.dedicated_single(&oauth, API, 22002, &roots[1]) &&
	       open_roles(&oauth, &api, &storage, &roots) && opener_refusals(&oauth) &&
	       shape_refusals(&oauth) && partial_unwind(&roots, 0) && partial_unwind(&roots, 1)
}

@(private)
constructor_refusals :: proc(roots: ^cert_store.Store) -> bool {
	fresh, dirty: tr.Dedicated_Peer(1)
	dirty.grants[0].port = 17
	return !tr.dedicated_single(nil, OAUTH, 1, roots) &&
	       !tr.dedicated_single(&fresh, OAUTH, 1, nil) &&
	       !tr.dedicated_single(&fresh, "", 1, roots) &&
	       !tr.dedicated_single(&fresh, OAUTH, 0, roots) &&
	       !tr.dedicated_single(&dirty, OAUTH, 1, roots) &&
	       dirty.kind == .Invalid && dirty.grants[0].port == 17 && dirty.setup.roots == nil &&
	       mem.check_zero_ptr(&fresh, size_of(fresh))
}

@(private)
refused :: proc(peer: ^tr.Dedicated_Peer($N), hosts: []string) -> bool {
	client: tr.Client
	defer if client.ready {tr.client_close(&client)}
	return tr.dedicated_open(peer, &client, hosts, context.allocator) == .Invalid_Request &&
	       mem.check_zero_ptr(&client, size_of(client))
}

@(private)
opener_refusals :: proc(peer: ^tr.Dedicated_Peer(1)) -> bool {
	hosts := [1]string{OAUTH}
	empty := [1]string{""}
	wrong := [1]string{API}
	both := [2]string{OAUTH, API}
	nil_peer: ^tr.Dedicated_Peer(1)
	zero: tr.Dedicated_Peer(1)
	// Negative only: the live original owns the foreign prefix.
	copied := peer^
	if !refused(nil_peer, hosts[:]) || !refused(&zero, hosts[:]) || !refused(&copied, hosts[:]) ||
	   !refused(peer, nil) || !refused(peer, empty[:]) || !refused(peer, wrong[:]) ||
	   !refused(peer, both[:]) ||
	   tr.dedicated_open(peer, nil, hosts[:], context.allocator) != .Invalid_Request {
		return false
	}
	client := tr.Client{options = {any_host = true}}
	defer if client.ready {tr.client_close(&client)}
	if tr.dedicated_open(peer, &client, hosts[:], context.allocator) != .Invalid_Request ||
	   client.ready || !client.options.any_host || client.options.test != nil {return false}

	kind := peer.kind
	defer peer.kind = kind
	kinds := [3]type_of(peer.kind){.Invalid, .Pair, transmute(type_of(peer.kind)) u8(255)}
	for bad_kind in kinds {
		peer.kind = bad_kind
		if !refused(peer, hosts[:]) {return false}
	}
	peer.kind = kind

	// All edited fields are restored before the next control.
	setup := peer.setup
	defer peer.setup = setup
	peer.setup.grants = peer.grants[:0]
	if !refused(peer, hosts[:]) {return false}
	peer.setup = setup
	peer.setup.roots = nil
	if !refused(peer, hosts[:]) {return false}
	peer.setup = setup
	peer.setup.resolve = nil
	if !refused(peer, hosts[:]) {return false}
	peer.setup.resolve = proc(_: rawptr, _: string, _: []tr.Address) -> int {return 0}
	if !refused(peer, hosts[:]) {return false}
	peer.setup = setup
	peer.setup.ctx = peer
	if !refused(peer, hosts[:]) {return false}
	peer.setup = setup
	peer.setup.sleep = proc(_: rawptr, _: type_of(tr.default_limits().total)) {}
	if !refused(peer, hosts[:]) {return false}
	peer.setup = setup
	peer.setup.wall = proc(_: rawptr) -> i64 {return 1}
	if !refused(peer, hosts[:]) {return false}
	peer.setup = setup
	peer.setup.dialed = proc(_: rawptr, _: tr.Address, _: u16) {}
	if !refused(peer, hosts[:]) {return false}
	peer.setup = setup
	peer.setup.first_write_admitted = proc(_: rawptr) {}
	if !refused(peer, hosts[:]) {return false}
	peer.setup = setup

	grant := peer.grants[0]
	defer peer.grants[0] = grant
	peer.grants[0].host = ""
	if !refused(peer, hosts[:]) {return false}
	peer.grants[0] = grant
	peer.grants[0].port = 0
	if !refused(peer, hosts[:]) {return false}
	peer.grants[0] = grant
	peer.grants[0].plain = true
	if !refused(peer, hosts[:]) {return false}
	peer.grants[0] = grant
	peer.grants[0].address = {127, 0, 0, 2}
	return refused(peer, hosts[:])
}

@(private)
shape_refusals :: proc(single: ^tr.Dedicated_Peer(1)) -> bool {
	hosts := [1]string{OAUTH}
	zero_capacity: tr.Dedicated_Peer(0)
	zero_capacity.kind = .Single
	zero_capacity.setup = {roots = single.setup.roots, resolve = single.setup.resolve}
	extra: tr.Dedicated_Peer(3)
	extra.kind = .Single
	extra.grants = {single.grants[0], {API, {127, 0, 0, 1}, 2, false}, {STORAGE, {127, 0, 0, 1}, 3, false}}
	extra.setup = {grants = extra.grants[:], roots = single.setup.roots, resolve = single.setup.resolve}
	if !refused(&zero_capacity, hosts[:]) || !refused(&extra, hosts[:]) {return false}

	pair: tr.Dedicated_Peer(2)
	when #config(NOKO_DOCS_FIXTURE, false) {
		if !tr.dedicated_pair(&pair, {OAUTH, API}, {1, 65535}, single.setup.roots) {return false}
		pair_resolver, single_resolver := pair.setup.resolve, single.setup.resolve
		defer single.setup.resolve = single_resolver
		pair.setup.resolve = single_resolver
		single.setup.resolve = pair_resolver
		if !refused(&pair, hosts[:]) || !refused(single, hosts[:]) {return false}
		pair.setup.resolve = pair_resolver
		pair.kind = .Single
		return refused(&pair, hosts[:])
	} else {
		// Structurally valid pair storage cannot enable the excluded family.
		pair.kind = .Pair
		pair.grants = {single.grants[0], {API, {127, 0, 0, 1}, 65535, false}}
		pair.setup = {grants = pair.grants[:], roots = single.setup.roots, resolve = single.setup.resolve}
		return refused(&pair, hosts[:])
	}
}

@(private)
open_roles :: proc(oauth, api, storage: ^tr.Dedicated_Peer(1), roots: ^[3]cert_store.Store) -> bool {
	hosts := [3]string{OAUTH, API, STORAGE}
	ports := [3]u16{1, 65535, 22003}
	peers := [3]^tr.Dedicated_Peer(1){oauth, api, storage}
	// lifetime: the allocator state and hosts remain live through all closes.
	state := Allocation_State{backing = context.allocator, fail_at = 1}
	a := mem.Allocator{counting_allocator, &state}
	clients: [3]tr.Client
	defer for i := len(clients) - 1; i >= 0; i -= 1 {
		if clients[i].ready {tr.client_close(&clients[i])}
	}
	for peer, i in peers {
		if tr.dedicated_open(peer, &clients[i], hosts[i:i+1], a) != .None {return false}
	}
	if state.calls != 0 ||
	   tr.dedicated_open(api, &clients[0], hosts[1:2], context.allocator) != .Invalid_Request {return false}
	for peer, i in peers {
		c := &clients[i]
		setup := c.options.test
		if !c.ready || len(c.options.hosts) != 1 || raw_data(c.options.hosts) != &hosts[i] ||
		   c.options.endpoint != nil || c.options.any_host || setup != &peer.setup ||
		   c.wipe.backing != a || c.allocator.procedure == nil || c.allocator.data != &c.wipe ||
		   setup.roots != &roots[i] || setup.ctx != nil || setup.sleep != nil || setup.wall != nil ||
		   setup.dialed != nil || setup.first_write_admitted != nil || setup.resolve == nil ||
		   len(setup.grants) != 1 || raw_data(setup.grants) != &peer.grants[0] {return false}
		g := setup.grants[0]
		if g.host != hosts[i] || g.port != ports[i] || g.plain || g.address != ([4]u8{127, 0, 0, 1}) {
			return false
		}
		marker := tr.ipv4(127, 0, 0, 2)
		out := [1]tr.Address{marker}
		if setup.resolve(setup.ctx, "ungranted.invalid", nil) != 0 ||
		   setup.resolve(setup.ctx, "ungranted.invalid", out[:]) != 0 || out[0] != marker {return false}
	}
	if !request_refusals(&clients[0], &state) {return false}
	for i := len(clients) - 1; i >= 0; i -= 1 {
		if !clients[i].ready || clients[i].options.test != &peers[i].setup {return false}
		tr.client_close(&clients[i])
		if !mem.check_zero_ptr(&clients[i], size_of(clients[i])) {return false}
	}
	return true
}

@(private)
partial_unwind :: proc(roots: ^[3]cert_store.Store, bad: int) -> bool {
	hosts := [2]string{OAUTH, API}
	hosts[bad] = "Uppercase.invalid"
	peers: [2]tr.Dedicated_Peer(1)
	clients: [2]tr.Client
	attempts := 0
	rejected := false
	for host, i in hosts {
		if !tr.dedicated_single(&peers[i], host, 1, &roots[i]) {break}
		attempts += 1
		if tr.dedicated_open(&peers[i], &clients[i], hosts[i:i+1], context.allocator) != .None {
			rejected = mem.check_zero_ptr(&clients[i], size_of(clients[i]))
			break
		}
	}
	ready := clients[0].ready == (bad == 1) && !clients[1].ready
	for i := len(clients) - 1; i >= 0; i -= 1 {
		if clients[i].ready {tr.client_close(&clients[i])}
	}
	return rejected && attempts == bad + 1 && ready && mem.check_zero_ptr(&clients, size_of(clients))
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
	request.url = "https://us-documentai.googleapis.com/"
	response, result = tr.perform(client, request)
	tr.response_destroy(&response)
	if result.code != .Host_Refused || result.delivery != .Not_Sent || state.calls != 0 {return false}

	// Stop at hop admission, before allocating headers or dialing.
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
		if result.code != expected || result.delivery != .Not_Sent || state.calls != 1 || checks != fail_at {
			return false
		}
	}
	return true
}
