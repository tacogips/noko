// Ordinary consumer of the Threads account provider, with a caller-owned peer.
package main

import "core:crypto/cert_store"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:time"
import auth "../../../../odin/connectors/auth"
import secret "../../../../odin/connectors/secret"
import accounts "../../../../odin/connectors/socialauth"
import threads "../../../../odin/connectors/thread"
import spec "../../../../odin/connectors/thread/spec"
import transport "../../../../odin/connectors/transport"

HOST :: "graph.threads.com"
APP :: "fixture app+&="
BEARER :: "fixture bearer+/%?"
REFRESHED :: "fixture renewed+/%?"
FUTURE_EXPIRY :: 4_102_444_800

// Stationary in run, through the synchronous provider call and client close.
// Transport invokes these observations on the foreground exchange.
Peer :: struct {
	binding: threads.Provider_Opener,
	grant: [1]transport.Test_Grant,
	setup: transport.Test_Setup,
	roots: cert_store.Store,
	allocator: mem.Allocator,
	port: u16,
	ready, active, revoke_on_dial, missing_grant, invalid: bool,
	opens, resolves, dials, writes: int,
}

active :: proc(user: rawptr) -> bool {
	return (^Peer)(user).active
}

resolve :: proc(user: rawptr, host: string, _: []transport.Address) -> int {
	p := (^Peer)(user)
	p.resolves += 1
	if host != HOST {p.invalid = true}
	return 0
}

dialed :: proc(user: rawptr, address: transport.Address, port: u16) {
	p := (^Peer)(user)
	p.dials += 1
	if address != transport.ipv4(127, 0, 0, 1) || port != p.port {p.invalid = true}
	if p.revoke_on_dial {p.active = false}
}

admitted :: proc(user: rawptr) {
	p := (^Peer)(user)
	p.writes += 1
	if !p.active {p.invalid = true}
}

open :: proc(user: rawptr, client: ^transport.Client, hosts: []string,
             allocator: mem.Allocator) -> transport.Code {
	p := (^Peer)(user)
	p.opens += 1
	if !p.ready || p.opens != 1 || len(hosts) != 1 || hosts[0] != HOST ||
	   allocator.procedure != p.allocator.procedure || allocator.data != p.allocator.data ||
	   p.setup.ctx != user || p.setup.roots != &p.roots || p.setup.resolve == nil ||
	   p.setup.dialed == nil || p.setup.first_write_admitted == nil ||
	   p.grant[0] != (transport.Test_Grant{host = HOST, address = {127, 0, 0, 1}, port = p.port}) ||
	   p.port == 0 {
		p.invalid = true
		return .Invalid_Request
	}
	if p.missing_grant {
		if len(p.setup.grants) != 0 {p.invalid = true; return .Invalid_Request}
	} else if len(p.setup.grants) != 1 || raw_data(p.setup.grants) != &p.grant[0] {
		p.invalid = true
		return .Invalid_Request
	}
	return transport.client_open(client, {hosts = hosts, test = &p.setup}, allocator)
}

verify :: proc(provider: ^threads.Provider_Context, mode: string, app, bearer: secret.Secret) -> bool {
	identity := accounts.Identity{"https://" + HOST, "100", "fixture-app", "threads_basic threads_content_publish"}
	switch mode {
	case "application", "wrong-app":
		identity.subject, identity.scopes = identity.client, ""
		accepted := threads.provider_verify(provider, identity, .Application, app, 0)
		return accepted == (mode == "application") && provider.verified_expiry == 0
	case "bearer":
		return threads.provider_verify(provider, identity, .Bearer, bearer, FUTURE_EXPIRY) &&
		       provider.verified_expiry == FUTURE_EXPIRY
	case "expiry", "stale":
		provider.verified_expiry = 23
		expiry, ok := threads.verified_expiry(provider, identity, bearer)
		want := i64(FUTURE_EXPIRY) if mode == "expiry" else 1
		return ok == (mode == "expiry") && expiry == want && provider.verified_expiry == want
	case "wrong-subject", "wrong-scopes", "extra-scope", "wrong-expiry":
		provider.verified_expiry = 23
		return !threads.provider_verify(provider, identity, .Bearer, bearer, FUTURE_EXPIRY) &&
		       provider.verified_expiry == 23
	case "mismatched-client":
		identity.client = "another-app"
		return !threads.provider_verify(provider, identity, .Bearer, bearer, FUTURE_EXPIRY)
	case "missing-app":
		provider.app = nil
		return !threads.provider_verify(provider, identity, .Bearer, bearer, FUTURE_EXPIRY)
	case "webhook":
		key, ok := secret.make_secret("\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b")
		if !ok {return false}
		defer secret.destroy(&key)
		body := [8]u8{'H', 'i', ' ', 'T', 'h', 'e', 'r', 'e'}
		provider.hook_body = body[:]
		provider.hook_signature = "sha256=b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"
		defer {
			provider.hook_body = nil
			provider.hook_signature = ""
		}
		identity.scopes = ""
		if !threads.provider_verify(provider, identity, .Webhook_Secret, key, 0) {return false}
		body[0] = 'h'
		return !threads.provider_verify(provider, identity, .Webhook_Secret, key, 0)
	}
	return false
}

refresh :: proc(provider: ^threads.Provider_Context, mode: string, bearer: secret.Secret) -> bool {
	grant := auth.Grant{client_id = "fixture-app", access = bearer}
	result := auth.Refreshed{expires_at = 23}
	defer secret.destroy(&result.access)
	defer secret.destroy(&result.refresh_key)
	if mode == "refresh-wrong-client" {grant.client_id = "another-app"}
	before := time.time_to_unix(time.now())
	status := threads.provider_refresh(provider, &grant, &result)
	switch mode {
	case "refresh":
		after := time.time_to_unix(time.now())
		return status == .Ok && result.access != nil && result.access != grant.access &&
		       secret.expose(result.access) == REFRESHED && result.refresh_key == nil &&
		       result.expires_at >= before + 3600 && result.expires_at <= after + 3600
	case "rejected", "malformed", "dropped":
		return status == .Rejected && result == (auth.Refreshed{expires_at = 23})
	case "missing-grant", "bad-ca", "bad-name", "cancel-before-write", "refresh-wrong-client":
		return status == .Failed && result == (auth.Refreshed{expires_at = 23})
	}
	return false
}

Observed :: struct {opens, resolves, dials, writes: int}

run :: proc(cert, mode: string, port: u16) -> bool {
	p := Peer{
		active = true, port = port, allocator = context.allocator,
		missing_grant = mode == "missing-grant", revoke_on_dial = mode == "cancel-before-write",
	}
	pem, io_error := os.read_entire_file(cert, context.allocator)
	if io_error != nil {return false}
	defer delete(pem)
	if len(pem) == 0 || len(pem) > 64 * 1024 {return false}
	cert_store.init(&p.roots)
	defer cert_store.destroy(&p.roots)
	if cert_store.append_pem(&p.roots, pem) != nil {return false}
	p.grant[0] = {host = HOST, address = {127, 0, 0, 1}, port = port}
	p.setup = {
		grants = nil if p.missing_grant else p.grant[:], roots = &p.roots, ctx = &p,
		resolve = resolve, dialed = dialed, first_write_admitted = admitted,
	}
	p.binding = {&p, open}
	p.ready = true
	app, app_ok := secret.make_secret(APP)
	if !app_ok {return false}
	defer secret.destroy(&app)
	bearer, bearer_ok := secret.make_secret(BEARER)
	if !bearer_ok {return false}
	defer secret.destroy(&bearer)
	provider := threads.Provider_Context{
		gate = {ctx = &p, active = active, deadline = time.tick_add(time.tick_now(), 10*time.Second)},
		app = app, client = "fixture-app", opener = &p.binding,
	}

	want: Observed
	ok: bool
	switch mode {
	case "webhook", "mismatched-client", "missing-app":
		ok = verify(&provider, mode, app, bearer)
	case "refresh-wrong-client":
		ok = refresh(&provider, mode, bearer)
	case "application", "wrong-app", "bearer", "expiry", "stale", "wrong-subject", "wrong-scopes", "extra-scope", "wrong-expiry":
		want = {1, 0, 1, 1}
		ok = verify(&provider, mode, app, bearer)
	case "refresh", "rejected", "malformed", "dropped":
		want = {1, 0, 1, 1}
		ok = refresh(&provider, mode, bearer)
	case "missing-grant":
		want = {1, 1, 0, 0}
		ok = refresh(&provider, mode, bearer)
	case "bad-ca", "bad-name", "cancel-before-write":
		want = {1, 0, 1, 0}
		ok = refresh(&provider, mode, bearer)
	case:
		return false
	}
	if !ok {
		fmt.eprintln("provider result or publication mismatch")
		return false
	}
	if p.invalid || (Observed{p.opens, p.resolves, p.dials, p.writes}) != want {
		fmt.eprintln("provider opener, lookup, dial or write observation mismatch")
		return false
	}
	return true
}

main :: proc() {
	if len(os.args) == 4 {
		port, ok := spec.decimal(os.args[2], 65535)
		if ok && port > 0 && run(os.args[1], os.args[3], u16(port)) {
			fmt.println("provider case passed")
			return
		}
	}
	fmt.eprintln("Threads provider fixture failed")
	os.exit(1)
}
