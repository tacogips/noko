#+test
#+build darwin
package connector_transport

import "core:crypto/cert_store"
import "core:mem"

Loopback_Pair :: struct {
	grants: [2]Test_Grant,
	setup: Test_Setup,
}

@(private = "file")
loopback_pair_refuse_resolution :: proc(_: rawptr, _: string, _: []Address) -> int {
	return 0
}

// lifetime: initialize fresh stationary storage before sharing. The pair,
// roots and callback owner are borrowed until both clients close.
loopback_pair_init :: proc(p: ^Loopback_Pair, hosts: [2]string, ports: [2]u16,
                           roots: ^cert_store.Store, owner: rawptr,
                           dialed: proc(ctx: rawptr, a: Address, port: u16),
                           first_write: proc(ctx: rawptr)) -> bool {
	if p == nil || p.setup.grants != nil || roots == nil || owner == nil ||
	   hosts[0] == "" || hosts[1] == "" || hosts[0] == hosts[1] ||
	   ports[0] == 0 || ports[1] == 0 {return false}
	for host, i in hosts {
		p.grants[i] = {host = host, address = {127, 0, 0, 1}, port = ports[i]}
	}
	p.setup = {
		grants = p.grants[:], roots = roots, ctx = owner, resolve = loopback_pair_refuse_resolution,
		dialed = dialed, first_write_admitted = first_write,
	}
	return true
}

loopback_pair_open :: proc(p: ^Loopback_Pair, client: ^Client, hosts: []string, allocator: mem.Allocator) -> Code {
	if p == nil || client == nil || len(hosts) != 1 {return .Invalid_Request}
	if len(p.setup.grants) != len(p.grants) || raw_data(p.setup.grants) != &p.grants[0] ||
	   p.setup.roots == nil || p.setup.ctx == nil || p.setup.resolve != loopback_pair_refuse_resolution ||
	   p.setup.sleep != nil || p.setup.wall != nil {return .Invalid_Request}
	if p.grants[0].host == p.grants[1].host {return .Invalid_Request}
	loopback := [4]u8{127, 0, 0, 1}
	for grant in p.grants {
		if grant.host == "" || grant.address != loopback ||
		   grant.plain || grant.port == 0 {return .Invalid_Request}
	}
	if hosts[0] != p.grants[0].host && hosts[0] != p.grants[1].host {return .Invalid_Request}
	return client_open(client, {hosts = hosts, test = &p.setup}, allocator)
}
