package googlemarketing_fixture

import "core:fmt"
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
