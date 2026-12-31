package googlemarketing_fixture

import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import registry "../../../../odin/connectors/registry"
import marketing "../../../../odin/connectors/googlemarketing"
import spec "../../../../odin/connectors/googlemarketing/spec"
import auth "../../../../odin/connectors/auth"
import intent "../../../../odin/connectors/intentstore"
import secret "../../../../odin/connectors/secret"
import soc "../../../../odin/connectors/socialauth"
import effects "../../../../odin/connectors/soceffects"
import transport "../../../../odin/connectors/transport"
import cert "core:crypto/cert_store"

BEARER :: "synthetic-marketing-bearer"
DEVELOPER :: "synthetic-marketing-developer"
PREPARED_CLIENT :: "synthetic-prepare-client"
PREPARED_CODE :: "synthetic-prepare-code"
ADS_SCOPE :: "https://www.googleapis.com/auth/adwords"
OAUTH_HOST :: "oauth2.googleapis.com"

Fixture :: struct {
	now: i64,
	cut: string,
}

die :: proc(reason: string) -> ! {
	fmt.eprintln(reason)
	os.exit(1)
}

alive :: proc(_: rawptr) -> bool {return true}
clock :: proc(ctx: rawptr) -> i64 {return (^Fixture)(ctx).now}

verify :: proc(_: rawptr, expected: soc.Identity, kind: soc.Credential_Kind, token: secret.Secret, expiry: i64) -> bool {
	if expected.issuer != "https://accounts.google.com" || expected.client != "fixture-client" || expected.subject != "fixture-subject" {
		return false
	}
	switch kind {
	case .Bearer: return expiry == 10000 && secret.expose(token) == BEARER
	case .App_Secret: return expiry == 0 && secret.expose(token) == DEVELOPER
	case .Invalid, .OAuth1, .Application, .Webhook_Secret, .Signing_Secret: return false
	}
	return false
}

Manual_Browser :: struct {
	now: i64,
	bad_state, prompt, presented, invalid, connected: bool,
	socket: net.TCP_Socket,
}

query_value :: proc(data, name: string) -> string {
	rest := data
	for rest != "" {
		part, _, tail := strings.partition(rest, "&")
		key, _, value := strings.partition(part, "=")
		if key == name {
			text, decoded := net.percent_decode(value, context.temp_allocator)
			return text if decoded else ""
		}
		rest = tail
	}
	return ""
}

// Consume the production manual presentation in memory. Only the numeric
// loopback redirect receives a request. No browser is opened.
manual_callback :: proc(ctx: rawptr, line: string) {
	browser := (^Manual_Browser)(ctx)
	AUTH_PREFIX :: "https://accounts.google.com/o/oauth2/v2/auth?"
	REDIRECT_PREFIX :: "http://127.0.0.1:"
	if line == "Open this address in a browser to sign in:" {browser.prompt = true; return}
	if !strings.has_prefix(line, AUTH_PREFIX) {return}
	if browser.presented || !browser.prompt {browser.invalid = true; return}
	browser.presented = true
	browser.invalid = true
	query := line[len(AUTH_PREFIX):]
	state := query_value(query, "state")
	redirect := query_value(query, "redirect_uri")
	if !strings.has_prefix(redirect, REDIRECT_PREFIX) || len(state) != 43 ||
	   query_value(query, "client_id") != PREPARED_CLIENT || query_value(query, "scope") != ADS_SCOPE ||
	   query_value(query, "response_type") != "code" || query_value(query, "code_challenge_method") != "S256" ||
	   len(query_value(query, "code_challenge")) != 43 {return}
	port, _, path := strings.partition(redirect[len(REDIRECT_PREFIX):], "/")
	n, parsed := strconv.parse_int(port, 10)
	if !parsed || n < 1 || n > 65535 || path != "" {return}
	socket, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = n})
	if err != nil {return}
	browser.socket, browser.connected = socket, true
	answer_state := state if !browser.bad_state else "incorrect-state"
	request := fmt.tprintf("GET /?state=%s&code=%s HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", answer_state, PREPARED_CODE)
	bytes := transmute([]u8)request
	for len(bytes) > 0 {
		written, failed := net.send_tcp(socket, bytes)
		if failed != nil || written <= 0 || written > len(bytes) {return}
		bytes = bytes[written:]
	}
	browser.invalid = false
}

auth_fixture :: proc(f: ^Fixture, home, pem, port: string, args: []string, deadline: time.Tick) -> bool {
	normalized_parts: [5]string
	role: [64]u8
	normalized, command, parsed := marketing.auth_args(args, &normalized_parts, &role)
	if !parsed || command.verb == .Help {return false}
	n, numbered := strconv.parse_int(port, 10)
	if !numbered || n < 1 || n > 65535 {return false}
	ca, read := os.read_entire_file(pem, context.allocator)
	if read != nil {return false}
	defer delete(ca)
	roots: cert.Store
	cert.init(&roots)
	defer cert.destroy(&roots)
	if cert.append_pem(&roots, ca) != nil {return false}
	hosts := [1]string{OAUTH_HOST}
	grants := [1]transport.Test_Grant{{host = OAUTH_HOST, address = {127,0,0,1}, port = u16(n)}}
	peer := transport.Test_Setup{grants = grants[:], roots = &roots,
		resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0}}
	browser := Manual_Browser{now = f.now, bad_state = f.cut == "bad-state"}
	defer if browser.connected {net.close(browser.socket)}
	auth_deadline := time.tick_add(time.tick_now(), 2*time.Second) if browser.bad_state else deadline
	gate := soc.Gate{f, alive, alive, auth_deadline}
	cancel: transport.Cancel
	host: marketing.Native_Host
	if !marketing.open_host(&host, home, command.verb == .Login, false, false, gate, &cancel, context.allocator) {
		_ = marketing.close_host(&host)
		return false
	}
	// The host borrows the CA, peer, cancellation flag, and manual browser
	// through this synchronous call. The native provider keeps all its checks.
	host.client_open = transport.client_open(&host.client, {hosts = hosts[:], test = &peer}) == .None
	if !host.client_open {
		_ = marketing.close_host(&host)
		return false
	}
	host.google_env.client = &host.client
	host.google_env.ctx = &browser
	host.google_env.say = manual_callback
	host.google_env.open = proc(_: rawptr, _: string) -> bool {return false}
	host.google_env.now = proc(ctx: rawptr) -> i64 {return (^Manual_Browser)(ctx).now}
	host.accounts.now, host.accounts.clock_ctx = clock, f
	out: [1024]u8
	code, length := soc.run_auth(&host.accounts, .Google_Marketing, normalized, out[:], marketing.private_login, &host)
	closed := marketing.close_host(&host)
	if !closed || browser.invalid {return false}
	fmt.printf("%d %v\n", code, browser.presented)
	return intent.write_all(posix.FD(1), out[:length])
}

seed :: proc(env: ^soc.Env, profile: soc.Profile, alias: string, kind: soc.Credential_Kind) {
	rights: [len(spec.ROWS)]soc.Right
	count := 0
	origin: soc.Origin
	for id in spec.ID {
		row := spec.get(id)
		p, selected := marketing.profile(row)
		if p != profile {continue}
		origin = selected
		rights[count] = {soc.Operation(id), row.name}
		count += 1
	}
	slice.sort_by(rights[:count], proc(a, b: soc.Right) -> bool {return a.name < b.name})
	targets := [?]string{
		"", "123", "456", "customers/123/adGroupAds/45~67", "customers/123/adGroupCriteria/45~67",
		"customers/123/adGroups/45", "customers/123/campaignBudgets/45", "customers/123/campaignCriteria/45~67",
		"customers/123/campaigns/45", "https://fixture.test/", "https://fixture.test/page", "pub-1",
	}
	policy := soc.Policy{
		version = soc.POLICY_VERSION, profile = profile, origin = origin, credential = kind, account = alias,
		owner = env.owner, issuer = "https://accounts.google.com", subject = "fixture-subject", client = "fixture-client",
		scopes = soc.profile_info(profile).scopes if kind == .Bearer else "",
		rights = rights[:count], targets = targets[:], roots = {""}, limits = {spec.REQUEST_BYTES, spec.RESPONSE_BYTES, 0, 3, 120},
	}
	value, allocated := secret.make_secret(BEARER if kind == .Bearer else DEVELOPER)
	if !allocated {die("fixture credential allocation")}
	defer secret.destroy(&value)
	supplied := auth.Grant{subject = policy.subject, client_id = policy.client, scopes = policy.scopes,
		access = value, expires_at = 10000 if kind == .Bearer else 0}
	_, status := soc.login(env, policy, supplied, {})
	if status != .Ok {die("fixture policy setup failed")}
}

main :: proc() {
	if len(os.args) < 6 {die("expected fixture root, CA, port, cutoff and mode")}
	f := Fixture{now = 1000, cut = os.args[4]}
	if f.cut == "expired" {f.now = 1300}
	if f.cut == "rollback" {f.now = 999}
	deadline := time.tick_add(time.tick_now(), 12*time.Second)
	mode := os.args[5]
	if mode == "auth" {
		if !auth_fixture(&f, os.args[1], os.args[2], os.args[3], os.args[6:], deadline) {
			die("offline Google Marketing auth fixture failed")
		}
		return
	}
	production_seed := mode == "seed-native"
	suffix := "/.noko/nokoapp/credentials" if production_seed else "/accounts"
	credentials, allocated := strings.concatenate({os.args[1], suffix})
	if allocated != nil {die("fixture directory allocation")}
	defer delete(credentials)
	accounts, opened := auth.open(credentials, mode == "seed" || production_seed)
	if opened != .Ok {die("fixture credentials open")}
	defer auth.close(&accounts)
	env := soc.Env{store = &accounts, owner = (marketing.OWNER if production_seed else "fixture"), catalog = marketing.catalog,
		scopes_allow = marketing.scopes_allow, now = clock, clock_ctx = &f,
		gate = {&f, alive, alive, deadline}, provider = {verify = verify}}
	if mode == "seed" || production_seed {
		family, registered := registry.find(spec.FAMILY)
		if !registered || family == nil || family.social == nil || len(family.social.operations) != 42 {
			die("native Google Marketing registration inventory")
		}
		seed(&env, .Ads_Reader, "ads-reader", .Bearer)
		seed(&env, .Ads_Writer, "ads-writer", .Bearer)
		seed(&env, .Ads_Deleter, "ads-deleter", .Bearer)
		seed(&env, .Ads_Admin, "ads-manager", .Bearer)
		seed(&env, .Ads_Admin, "ads-client", .Bearer)
		seed(&env, .Ads_Reader, "reader-dev", .App_Secret)
		seed(&env, .Ads_Writer, "writer-dev", .App_Secret)
		seed(&env, .Ads_Deleter, "deleter-dev", .App_Secret)
		seed(&env, .Ads_Admin, "admin-dev", .App_Secret)
		seed(&env, .AdSense_Reader, "sense", .Bearer)
		seed(&env, .AdMob_Reader, "mob", .Bearer)
		seed(&env, .Analytics_Data_Reader, "data", .Bearer)
		seed(&env, .Search_Console_Reader, "console", .Bearer)
		return
	}
	if len(os.args) < 7 {die("missing operation")}
	command, parsed := marketing.parse(os.args[6:])
	if !parsed {
		fmt.println("2 Invalid 0 0 false")
		return
	}
	port, number := strconv.parse_int(os.args[3], 10)
	if !number || port < 1 || port > 65535 {die("fixture port")}
	root, cloned := strings.clone_to_cstring(os.args[1])
	if cloned != nil {die("fixture journal path allocation")}
	defer delete(root)
	dir := posix.open(root, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {die("fixture journal open")}
	defer if posix.close(dir) != .OK {die("fixture journal close")}
	ca, read := os.read_entire_file(os.args[2], context.allocator)
	if read != nil {die("fixture CA read")}
	defer delete(ca)
	roots: cert.Store
	cert.init(&roots)
	defer cert.destroy(&roots)
	if cert.append_pem(&roots, ca) != nil {die("fixture CA parse")}
	grants := [?]transport.Test_Grant{
		{host = "googleads.googleapis.com", address = {127,0,0,1}, port = u16(port)},
		{host = "adsense.googleapis.com", address = {127,0,0,1}, port = u16(port)},
		{host = "admob.googleapis.com", address = {127,0,0,1}, port = u16(port)},
		{host = "analyticsdata.googleapis.com", address = {127,0,0,1}, port = u16(port)},
		{host = "www.googleapis.com", address = {127,0,0,1}, port = u16(port)},
		{host = "searchconsole.googleapis.com", address = {127,0,0,1}, port = u16(port)},
	}
	peer := transport.Test_Setup{grants = grants[:], roots = &roots,
		resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0}}
	key := marketing.commitment("test-only", "offline Google Marketing")
	host := marketing.Host{&env, {
		user = &f, dir = dir, key = &key, deadline = deadline, test_transport = &peer,
		live = alive, wall_seconds = clock,
		fault = proc(ctx: rawptr, at: effects.Fault, ordinal: u32) -> bool {
			cut := (^Fixture)(ctx).cut
			if cut == "invite-receipt" {return at != .After_Receipt || ordinal != 1}
			if cut == "lookup-receipt" {return at != .After_Receipt || ordinal != 2}
			return true
		},
	}}
	coordinate, launch: [32]u8
	if mode == "saved" || mode == "bind-fresh" || mode == "bind-resume" {
		coordinate = marketing.commitment("test-only", "saved revision", "step")
		if mode == "saved" && command.mode == .Apply {launch = marketing.commitment("test-only", "dispatch ticket")}
	}
	if mode == "bind-fresh" || mode == "bind-resume" {
		seal, bound := marketing.bind(&host, command, coordinate, {}, mode == "bind-fresh", context.allocator)
		buffer: [64]u8
		if bound {fmt.println(marketing.encode_hex(seal[:], buffer[:]))} else {fmt.println("refused")}
		return
	}
	out, alloc := make([]u8, spec.RESPONSE_BYTES + 1)
	if alloc != nil {die("fixture output allocation")}
	defer delete(out)
	sink := out[:8] if mode == "short" else out
	code, result := marketing.run(&host, command, coordinate, launch, sink, context.allocator)
	o := result.outcome
	fmt.printf("%d %v %d %d %v\n", code, o.category, o.phase, o.confirmed, o.durable)
	_ = intent.write_all(posix.FD(1), out[:o.written])
}
