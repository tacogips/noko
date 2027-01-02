// External foreground consumer of the production TikTok Business adapter.
package main

import "core:crypto/cert_store"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import tt "../../../../odin/connectors/tiktokbusiness"
import spec "../../../../odin/connectors/tiktokbusiness/spec"
import auth "../../../../odin/connectors/auth"
import sa "../../../../odin/connectors/socialauth"
import sec "../../../../odin/connectors/secret"
import tr "../../../../odin/connectors/transport"

Fixture :: struct {
	now: i64,
	sends: int,
}

fail :: proc(what: string) -> ! {
	fmt.eprintln(what)
	os.exit(1)
}

active :: proc(_: rawptr) -> bool {return true}
wall :: proc(user: rawptr) -> i64 {return (^Fixture)(user).now}

seed :: proc(host: ^tt.Host, replace: bool) {
	primary, token_ok := sec.make_secret("synthetic-token")
	app, app_ok := sec.make_secret("synthetic-app+secret")
	if !token_ok || !app_ok {fail("fixture secret allocation")}
	defer sec.destroy(&primary)
	defer sec.destroy(&app)
	reader := [6]sa.Right{
		{sa.Operation(spec.ID.Adgroups_List), "adgroups.list"},
		{sa.Operation(spec.ID.Ads_List), "ads.list"},
		{sa.Operation(spec.ID.Advertisers_Get), "advertisers.get"},
		{sa.Operation(spec.ID.Advertisers_List), "advertisers.list"},
		{sa.Operation(spec.ID.Campaigns_List), "campaigns.list"},
		{sa.Operation(spec.ID.Reports_Integrated), "reports.integrated"},
	}
	writer := [3]sa.Right{
		{sa.Operation(spec.ID.Adgroups_Status_Update), "adgroups.status.update"},
		{sa.Operation(spec.ID.Ads_Status_Update), "ads.status.update"},
		{sa.Operation(spec.ID.Campaigns_Status_Update), "campaigns.status.update"},
	}
	aux := [1]sa.Right{reader[3]}
	targets := [2]string{"", "123"}
	roots := [2]string{"", host.input_policy_root}
	for alias in ([]string{"br", "bw", "app"}) {
		if replace && alias != "bw" {continue}
		p := sa.Policy{version = 1, profile = .TikTok_Reader, origin = .TikTok, credential = .Bearer,
			account = alias, owner = "local", issuer = spec.ORIGIN, subject = "123", client = "321",
			scopes = "fixture-ads", rights = reader[:], targets = targets[:], roots = roots[:],
			limits = {spec.INPUT_LIMIT, spec.BODY_LIMIT, spec.INPUT_LIMIT, spec.ATTEMPTS, 120}}
		token, proof, expiry := primary, app, i64(1_900_000_000)
		if alias == "bw" {
			p.profile, p.rights, p.targets, p.roots = .TikTok_Writer, writer[:], targets[1:], roots[:1]
		}
		if alias == "app" {
			p.credential, p.scopes, p.rights, p.targets, p.roots = .App_Secret, "", aux[:], targets[:1], roots[:1]
			token, proof, expiry = app, primary, 0
		}
		observed, status := sa.observe(host.auth, p.profile, alias)
		if status != .Ok && status != .Absent {fail("observe synthetic login")}
		_, result := tt.import_login(host, p, token, proof, expiry, {observed.state, observed.generation, observed.login})
		auth.summary_destroy(&observed)
		if result != .Ok {fmt.eprintln("seed", alias, result); os.exit(1)}
	}
}

main :: proc() {
	if len(os.args) < 7 {fail("driver STORE CA PORT UNIX MODE COMMAND...")}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	root, ca, port_text, unix, mode := os.args[1], os.args[2], os.args[3], os.args[4], os.args[5]
	port, valid_port := strconv.parse_u64(port_text, 10)
	now, valid_time := strconv.parse_i64(unix, 10)
	if !valid_port || port == 0 || port > 65535 || !valid_time {fail("invalid fixture clock or port")}
	fixture := Fixture{now = now}
	end := time.tick_add(time.tick_now(), 8*time.Second)
	path, copied := strings.clone_to_cstring(root, a)
	if copied != nil {fail("copy fixture root")}
	dir := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {fail("open fixture root")}
	defer if posix.close(dir) != .OK {fail("close fixture root")}
	pem, io_err := os.read_entire_file(ca, a)
	if io_err != nil {fail("load synthetic trust root")}
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	if cert_store.append_pem(&roots, pem) != nil {fail("decode synthetic trust root")}
	peers := [1]tr.Test_Grant{{host = spec.HOST, address = {127, 0, 0, 1}, port = u16(port)}}
	test := tr.Test_Setup{grants = peers[:], roots = &roots, ctx = &fixture,
		resolve = proc(_: rawptr, _: string, _: []tr.Address) -> int {return 0},
		first_write_admitted = proc(user: rawptr) {(^Fixture)(user).sends += 1}}
	credentials, path_err := strings.concatenate({root, "/credentials"}, a)
	if path_err != nil {fail("make fixture credentials path")}
	account, opened := auth.open(credentials, mode == "seed")
	if opened != .Ok {fail("open fixture credentials")}
	defer auth.close(&account)
	env := sa.Env{store = &account, owner = "local", catalog = tt.catalog, scopes_allow = tt.scopes_allow,
		now = wall, clock_ctx = &fixture, gate = {&fixture, active, active, end}}
	key := tt.commitment("fixture", {"private test key"})
	host := tt.Host{auth = &env, input_root = dir, input_policy_root = root,
		effects = {user = &fixture, dir = dir, key = &key, deadline = end, live = active, test_transport = &test}}
	if mode == "seed" || mode == "replace" {seed(&host, mode == "replace"); return}
	command, parsed := tt.parse(os.args[6:], a)
	if !parsed {fmt.println("Invalid 0 false"); return}
	request := tt.Request{command = command}
	switch mode {
	case "standalone":
	case "saved-preview", "saved-run", "saved-reopen", "wrong-snapshot", "wrong-store":
		request.preview = tt.commitment("fixture saved preview", {"catalog owner", "run definition", "change"})
		request.launch = tt.commitment("fixture saved launch", {"catalog owner", "store identity", "serial"})
		if mode == "saved-preview" || mode == "saved-reopen" {request.launch = {}}
		if mode == "wrong-snapshot" {request.preview = tt.commitment("fixture saved preview", {"different revision"})}
		if mode == "wrong-store" {request.launch = tt.commitment("fixture saved launch", {"different store"})}
	case: fail("fixture driver mode")
	}
	out: [16384]u8
	if mode == "saved-run" || mode == "saved-reopen" || mode == "wrong-snapshot" || mode == "wrong-store" {
		seal, bound := tt.bind_saved(&host, request, mode != "saved-reopen" && mode != "wrong-store", a)
		if !bound {fmt.println("Denied", fixture.sends, false); return}
		if mode == "saved-reopen" {fmt.println("Bound", fixture.sends, true); return}
		n, outcome := tt.run_saved(&host, request, seal, out[:], context.allocator)
		fmt.println(outcome.category, fixture.sends, outcome.durable)
		if n > 0 {fmt.print(string(out[:n]))}
		return
	}
	n, outcome := tt.run(&host, request, out[:], context.allocator)
	fmt.println(outcome.category, fixture.sends, outcome.durable)
	if n > 0 {fmt.print(string(out[:n]))}
}
