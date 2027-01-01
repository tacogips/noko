#+build darwin
package dedicated_cases

import "core:crypto/cert_store"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../../../odin/connectors/auth"
import secret "../../../odin/connectors/secret"
import transport "../../../odin/connectors/transport"
import wrike "../../../odin/connectors/wrike"
import spec "../../../odin/connectors/wrike/spec"

// Parse-only X.509 fixture with a synthetic name, expired dates, unknown
// algorithm OIDs, and placeholder key and signature bytes. No TLS uses it.
@(private)
ROOT_PEM :: `-----BEGIN CERTIFICATE-----
MIGHMHcCAQEwCAYGKwYBBAEAMBsxGTAXBgNVBAMMEFdyaWtlIHBhcnNlLW9ubHkw
HhcNMDAwMTAxMDAwMDAwWhcNMDAwMTAyMDAwMDAwWjAbMRkwFwYDVQQDDBBXcmlr
ZSBwYXJzZS1vbmx5MA4wCAYGKwYBBAEAAwIAADAIBgYrBgEEAQADAgAA
-----END CERTIFICATE-----
`

@(private)
BAD_PEM :: `-----BEGIN CERTIFICATE-----
AA==
-----END CERTIFICATE-----
`

@(private)
HOST :: "www.wrike.com"

@(private)
FIXTURE_NOW :: 1000

@(private)
FIXTURE_EXPIRY :: 2000

// The caller keeps this owner stationary until all Env and Client borrows end.
Peer :: struct {
	roots: cert_store.Store,
	grants: [len(spec.HOSTS)]transport.Test_Grant,
	setup: transport.Test_Setup,
	port: u16,
	initialized: bool,
}

// pem is borrowed read-only for the duration of parsing.
prepare :: proc(p: ^Peer, port: u16, pem: []u8) -> bool {
	if p == nil || !mem.check_zero_ptr(p, size_of(Peer)) ||
	   port == 0 || len(pem) == 0 || len(pem) > 64 * 1024 {
		return false
	}
	names := [3]string{HOST, "app-eu.wrike.com", "app-us2.wrike.com"}
	if spec.HOSTS != names {return false}

	cert_store.init(&p.roots)
	p.initialized = true
	if cert_store.append_pem(&p.roots, pem) != nil || len(p.roots.roots) == 0 {
		destroy(p)
		return false
	}
	for host, i in names {
		p.grants[i] = {host, {127, 0, 0, 1}, port, false}
	}
	p.port = port
	p.setup = {grants = p.grants[:], roots = &p.roots}
	return true
}

destroy :: proc(p: ^Peer) {
	if p == nil {return}
	if p.initialized {cert_store.destroy(&p.roots)}
	p^ = {}
}

exercise :: proc() -> bool {
	peer: Peer
	defer destroy(&peer)
	root_pem: string = ROOT_PEM
	pem := transmute([]u8)root_pem
	if !preparation_refusals(pem) || !prepare(&peer, 65535, pem) ||
	   prepare(&peer, 1, pem) || !client_observations(&peer) {
		return false
	}
	ok := private_store_cases(&peer)
	destroy(&peer)
	destroy(&peer)
	return ok && mem.check_zero_ptr(&peer, size_of(peer))
}

@(private)
preparation_refusals :: proc(pem: []u8) -> bool {
	fresh: Peer
	defer destroy(&fresh)
	occupied := Peer{port = 17}
	defer destroy(&occupied)
	non_certificate: string = "text without a certificate"
	if prepare(nil, 1, pem) || prepare(&fresh, 0, pem) || prepare(&fresh, 1, nil) ||
	   prepare(&occupied, 1, pem) || occupied.port != 17 || occupied.initialized ||
	   prepare(&fresh, 1, transmute([]u8)non_certificate) ||
	   !mem.check_zero_ptr(&fresh, size_of(fresh)) {
		return false
	}

	// The first block loads before the second one fails. The owner must unwind
	// both that partial store and its initialization marker.
	partial_pem: string = ROOT_PEM + BAD_PEM
	partial := transmute([]u8)partial_pem
	if prepare(&fresh, 1, partial) || !mem.check_zero_ptr(&fresh, size_of(fresh)) {
		return false
	}
	return prepare(&fresh, 1, pem) && fresh.port == 1 && len(fresh.roots.roots) == 1
}

@(private)
client_observations :: proc(peer: ^Peer) -> bool {
	if !peer.initialized || peer.port != 65535 || len(peer.roots.roots) != 1 ||
	   peer.setup.roots != &peer.roots || len(peer.setup.grants) != len(spec.HOSTS) ||
	   raw_data(peer.setup.grants) != &peer.grants[0] || peer.setup.resolve != nil {
		return false
	}
	for name, i in spec.HOSTS {
		grant := peer.grants[i]
		if grant.host != name || grant.port != peer.port || grant.plain ||
		   grant.address != ([4]u8{127, 0, 0, 1}) {
			return false
		}
		hosts := [1]string{name}
		client: transport.Client
		allocator := context.allocator
		if transport.client_open(&client, {hosts = hosts[:], test = &peer.setup}, allocator) != .None {
			return false
		}
		ready := client.ready && len(client.options.hosts) == 1 &&
		         raw_data(client.options.hosts) == &hosts[0] && client.options.test == &peer.setup &&
		         client.options.endpoint == nil && !client.options.any_host &&
		         client.wipe.backing == allocator && client.allocator.data == &client.wipe
		transport.client_close(&client)
		if !ready || !mem.check_zero_ptr(&client, size_of(client)) {return false}
	}

	hosts := [1]string{HOST}
	bad_grants := [1]transport.Test_Grant{{HOST, {127, 0, 0, 1}, 0, false}}
	bad := transport.Test_Setup{grants = bad_grants[:], roots = &peer.roots}
	client: transport.Client
	defer transport.client_close(&client)
	if transport.client_open(&client, {hosts = hosts[:], test = &bad}) != .Invalid_Request ||
	   !mem.check_zero_ptr(&client, size_of(client)) ||
	   transport.client_open(&client, {hosts = hosts[:], test = &peer.setup}) != .None {
		return false
	}

	// The peer has a grant for the other host, but this client does not.
	refused_response, refused := transport.perform(&client, {method = .GET, url = "https://app-eu.wrike.com/"})
	transport.response_destroy(&refused_response)
	cancel: transport.Cancel
	transport.cancel(&cancel)
	stopped_response, stopped := transport.perform(&client, {
		method = .GET, url = "https://www.wrike.com/", cancel = &cancel,
	})
	transport.response_destroy(&stopped_response)
	return refused.code == .Host_Refused && refused.delivery == .Not_Sent &&
	       stopped.code == .Cancelled && stopped.delivery == .Not_Sent
}

@(private)
private_store_cases :: proc(peer: ^Peer) -> bool {
	// The coordinator supplies private TMPDIR. The canonical spelling is
	// required by auth.open, which rejects symlinked path components.
	tmp := posix.getenv("TMPDIR")
	resolved, pattern: [posix.PATH_MAX]u8
	if tmp == nil || posix.realpath(tmp, raw_data(resolved[:])) == nil {return false}
	base := string(cstring(raw_data(resolved[:])))
	suffix :: "/wrike-offline.XXXXXXXX"
	if len(base) + len(suffix) >= len(pattern) {return false}
	copy(pattern[:], base)
	copy(pattern[len(base):], suffix)
	path := posix.mkdtemp(raw_data(pattern[:]))
	if path == nil {return false}

	dir := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	ok := false
	if dir >= 0 {
		ok = store_cases(peer, dir, string(path))
		if posix.close(dir) != .OK {ok = false}
	}
	removed := os.remove_all(string(path)) == nil
	return ok && removed
}

@(private)
store_cases :: proc(peer: ^Peer, dir: posix.FD, path: string) -> bool {
	owner, owned := wrike.owner_of(dir)
	if !owned {return false}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	credentials, joined := strings.concatenate({path, "/credentials"}, a)
	if joined != nil {return false}
	store, opened := auth.open(credentials, true)
	if opened != .Ok {return false}
	defer auth.close(&store)

	// The store, descriptor and peer outlive every synchronous Env copy.
	env := wrike.Env{
		store = &store, root = dir, owner = owner,
		deadline = time.tick_add(time.tick_now(), 30 * time.Second), test = &peer.setup,
		now = proc(_: rawptr) -> i64 {return FIXTURE_NOW},
	}
	if !wrike.active(&env) {return false}
	policy, valid := decode_reader(owner, "offline-reader", `{"kind":"token"}`, a)
	if !valid {return false}

	wrong_owner := env
	wrong_owner.owner.inode = 0
	_, decoded_for_wrong_owner := wrike.decode_policy(policy.canonical, wrong_owner.owner, a)
	refused_generation, refused_login := wrike.login(&wrong_owner, {policy = &policy, token = "synthetic-access"})
	_, state, absent := wrike.inspect(&env, policy.account, HOST, a)
	if decoded_for_wrong_owner || wrike.active(&wrong_owner) ||
	   refused_generation != 0 || refused_login != .Invalid ||
	   state != .Absent || absent != .Absent {
		return false
	}

	generation, logged := wrike.login(&env, {policy = &policy, token = "synthetic-access"})
	reader, reader_active, inspected := wrike.inspect(&env, policy.account, HOST, a)
	_, _, other_host_status := wrike.inspect(&env, policy.account, "app-eu.wrike.com", a)
	_, _, unowned := wrike.inspect(&wrong_owner, policy.account, HOST, a)
	if generation != 1 || logged != .Ok || !matches_reader(&reader, reader_active, inspected, &policy) ||
	   other_host_status != .Conflict || unowned != .Invalid {
		return false
	}

	oauth, decoded := decode_reader(owner, "offline-oauth", `{"kind":"oauth","clientId":"fixture-client"}`, a)
	if !decoded || !seed_oauth(&store, &oauth) {return false}
	bound, bound_state, bound_status := wrike.inspect(&env, oauth.account, HOST, a)
	if !matches_reader(&bound, bound_state, bound_status, &oauth) || bound.expires != FIXTURE_EXPIRY {
		return false
	}

	// No client is live while the owner temporarily removes its dial grants.
	// Env.test still borrows the same setup when the production paths open
	// their clients. Restore it before the observation storage goes away.
	observed: Refusal_Observation
	full_setup := peer.setup
	peer.setup = {
		roots = &peer.roots, ctx = &observed, resolve = refuse_resolution, dialed = observe_dial,
	}
	defer peer.setup = full_setup
	if !query_refusals(&env, &reader, &observed, a) ||
	   !refresh_refusals(&env, &bound, &observed) {
		return false
	}
	reader_after, reader_state, reader_status := wrike.inspect(&env, policy.account, HOST, a)
	oauth_after, oauth_state, oauth_status := wrike.inspect(&env, oauth.account, HOST, a)
	return matches_reader(&reader_after, reader_state, reader_status, &policy) &&
	       matches_reader(&oauth_after, oauth_state, oauth_status, &oauth) &&
	       reader_after.auth == reader.auth && reader_after.expires == reader.expires &&
	       oauth_after.auth == bound.auth && oauth_after.expires == bound.expires
}

@(private)
decode_reader :: proc(owner: wrike.Root_Identity, account, credential_json: string,
                      allocator: mem.Allocator) -> (wrike.Policy, bool) {
	// Both callers supply fixed synthetic account names and credential JSON.
	uid, device, inode: [20]u8
	parts := [?]string{
		`{"version":1,"family":"wrike","owner":{"uid":`, strconv.write_uint(uid[:], owner.uid, 10),
		`,"device":`, strconv.write_uint(device[:], owner.device, 10),
		`,"inode":`, strconv.write_uint(inode[:], owner.inode, 10),
		`},"account":"`, account,
		`","subject":"fixture-tenant","role":"reader","scope":"wsReadOnly",` +
		`"origin":"https://www.wrike.com","credential":`, credential_json,
		`,"rights":[{"operation":"tasks.get","target":{"kind":"task","id":"T"},` +
		`"maxPages":1,"maxItems":1,"maxBytes":4096}]}`,
	}
	buffer: [1024]u8
	used := 0
	for part in parts {
		if len(part) >= len(buffer) - used {return {}, false}
		used += copy(buffer[used:], part)
	}
	return wrike.decode_policy(string(buffer[:used]), owner, allocator)
}

@(private)
matches_reader :: proc(b: ^wrike.Binding, state: auth.State, status: auth.Status, p: ^wrike.Policy) -> bool {
	return status == .Ok && state == .Active && b.policy.canonical == p.canonical &&
	       b.policy.scope == "wsReadOnly" && b.auth.generation == 1 && b.auth.login != {}
}

@(private)
seed_oauth :: proc(store: ^auth.Store, p: ^wrike.Policy) -> bool {
	// Seed the OAuth profile for the refresh sink without invoking the loopback
	// authorization listener. Token login above covers Wrike's public login.
	access, made := secret.make_secret("synthetic-oauth-access")
	if !made {return false}
	defer secret.destroy(&access)
	refresh, created := secret.make_secret("synthetic-refresh")
	if !created {return false}
	defer secret.destroy(&refresh)
	generation, status := auth.put(store, spec.FAMILY, p.account, {
		subject = p.subject, scopes = p.scope, client_id = p.client, policy = p.canonical,
		access = access, refresh_key = refresh, expires_at = FIXTURE_EXPIRY,
	}, observed = auth.Observed{})
	return status == .Ok && generation == 1
}

@(private)
Refusal_Observation :: struct {
	resolutions, dials: int,
	unexpected_host: bool,
}

@(private)
refuse_resolution :: proc(ctx: rawptr, host: string, _: []transport.Address) -> int {
	seen := (^Refusal_Observation)(ctx)
	seen.resolutions += 1
	seen.unexpected_host |= host != HOST
	return 0
}

@(private)
observe_dial :: proc(ctx: rawptr, _: transport.Address, _: u16) {
	(^Refusal_Observation)(ctx).dials += 1
}

@(private)
query_refusals :: proc(env: ^wrike.Env, reader: ^wrike.Binding, observed: ^Refusal_Observation,
                       allocator: mem.Allocator) -> bool {
	options := wrike.Query_Options{document = `{ task(id:"T") { id } }`, single = true}
	if wrike.validate_query(options) {return false}
	options.grants[.Tasks_Get] = true
	if !wrike.validate_query(options) {return false}

	denied := options
	denied.document = `{ task(id:"OTHER") { id } }`
	if !wrike.validate_query(denied) || !query_unavailable(env, reader, denied, allocator) ||
	   observed.resolutions != 0 || observed.dials != 0 {
		return false
	}
	return query_unavailable(env, reader, options, allocator) &&
	       observed.resolutions == 1 && observed.dials == 0 && !observed.unexpected_host
}

@(private)
query_unavailable :: proc(env: ^wrike.Env, reader: ^wrike.Binding, options: wrike.Query_Options,
                          allocator: mem.Allocator) -> bool {
	answer, result := wrike.query(env, reader, options, allocator)
	defer delete(answer, allocator)
	return answer == nil && result == .Unavailable
}

@(private)
refresh_refusals :: proc(env: ^wrike.Env, binding: ^wrike.Binding, observed: ^Refusal_Observation) -> bool {
	stale := binding^
	stale.auth.generation += 1
	generation, refreshed := wrike.refresh_profile(env, &stale)
	if refreshed || generation != 0 || observed.resolutions != 1 || observed.dials != 0 {
		return false
	}
	generation, refreshed = wrike.refresh_profile(env, binding)
	return !refreshed && generation == 0 &&
	       observed.resolutions == 2 && observed.dials == 0 && !observed.unexpected_host
}
