// Synthetic offline consumer of the native family parser, policy and executor.
package main

import "core:crypto/cert_store"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../../../../odin/connectors/auth"
import ga "../../../../odin/connectors/googleanalytics"
import spec "../../../../odin/connectors/googleanalytics/spec"
import secret "../../../../odin/connectors/secret"
import effects "../../../../odin/connectors/soceffects"
import social "../../../../odin/connectors/socialauth"
import transport "../../../../odin/connectors/transport"

Fixture :: struct {
	wall: i64,
	cut: string,
}

fail :: proc(message: string) -> ! {
	fmt.eprintln(message)
	os.exit(1)
}

live :: proc(_: rawptr) -> bool {return true}
clock :: proc(user: rawptr) -> i64 {return (^Fixture)(user).wall}

fixture_target :: proc(name: string) -> string {
	switch name {
	case "ga_account", "ga_search_change_history_events": return "accounts/1"
	case "ga_metadata": return "properties/123/metadata"
	case "gtm_tags", "gtm_create_tag": return "accounts/123/containers/456/workspaces/789"
	case "ga_run_report", "ga_create_audience", "ga_delete_property": return "properties/123"
	}
	return ""
}

main :: proc() {
	if len(os.args) < 6 do fail("expected store, CA, port, case and native argv")
	a := context.allocator
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, a, a)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)
	cmd, parsed := ga.parse(os.args[5:], scratch)
	if !parsed || (cmd.mode != .Status && !ga.preflight(cmd, scratch)) {
		fmt.println(2, "Invalid")
		return
	}
	row := spec.get(cmd.id)
	target := fixture_target(row.name)
	if target == "" do fail("unexpected fixture operation")
	port, port_ok := strconv.parse_u64(os.args[3])
	if !port_ok || port == 0 || port > 65535 do fail("bad fixture port")
	path, err := strings.clone_to_cstring(os.args[1], scratch)
	if err != nil do fail("copy fixture root")
	dir := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 do fail("open fixture root")
	defer if posix.close(dir) != .OK {fail("close fixture root")}
	credentials, st := auth.open(os.args[1], false)
	if st != .Ok do fail("open fixture credentials")
	defer auth.close(&credentials)
	pem, pem_error := os.read_entire_file(os.args[2], a)
	if pem_error != nil do fail("read private CA")
	defer delete(pem, a)
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	if cert_store.append_pem(&roots, pem) != nil do fail("parse private CA")
	test_right := [1]transport.Test_Grant{{host = spec.host(row.service), address = {127, 0, 0, 1}, port = u16(port)}}
	test_peer := transport.Test_Setup{
		grants = test_right[:], roots = &roots,
		resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0},
	}
	f := Fixture{1000, os.args[4]}
	deadline := time.tick_add(time.tick_now(), 15*time.Second)
	env := social.Env{
		store = &credentials, owner = "private-analytics-fixture", catalog = ga.catalog, scopes_allow = ga.scopes_allow,
		now = clock, clock_ctx = &f, gate = {&f, live, live, deadline},
		provider = {verify = proc(_: rawptr, id: social.Identity, kind: social.Credential_Kind,
		                           token: secret.Secret, expiry: i64) -> bool {
			return id.subject == "synthetic-subject" && kind == .Bearer && secret.expose(token) == "synthetic-token" && expiry == 3000
		}},
	}
	profile := ga.profile(row.role)
	setup_role := profile
	setup_right := social.Right{social.Operation(row.id), row.name}
	if f.cut == "reader-login" {
		setup_role = .Analytics_Reader
		read_row := spec.get(spec.resolve("ga_account"))
		setup_right = {social.Operation(read_row.id), read_row.name}
	}
	summary, observed := social.observe(&env, setup_role, cmd.account)
	defer auth.summary_destroy(&summary)
	if observed == .Absent {
		info := social.profile_info(setup_role)
		rights := [1]social.Right{setup_right}
		targets, roots_allow := [1]string{target}, [1]string{""}
		policy := social.Policy{
			version = 1, profile = setup_role, origin = ga.origin(row.service), credential = .Bearer,
			account = cmd.account, owner = env.owner, issuer = "https://accounts.google.com",
			subject = "synthetic-subject", client = "synthetic-client", scopes = info.scopes,
			rights = rights[:], targets = targets[:], roots = roots_allow[:],
			limits = {spec.MAX_DOCUMENT, spec.MAX_REPLY, 0, 100, 30},
		}
		access, made := secret.make_secret("synthetic-token")
		if !made do fail("construct synthetic secret")
		defer secret.destroy(&access)
		grant := auth.Grant{subject = policy.subject, client_id = policy.client,
			scopes = policy.scopes, expires_at = 3000, access = access}
		if _, saved := social.login(&env, policy, grant, {}); saved != .Ok do fail("fixture login refused")
	} else if observed != .Ok {
		fail("fixture status refused")
	}
	if f.cut == "expired" do f.wall = 1300
	key := ga.digest({"synthetic-private-key"})
	host := ga.Host{auth = &env, execution = {
		user = &f, dir = dir, key = &key, deadline = deadline, live = live, wall_seconds = clock,
		test_transport = &test_peer,
		fault = proc(user: rawptr, at: effects.Fault, _: u32) -> bool {
			return (^Fixture)(user).cut != "after-wire" || at != .After_Wire
		},
	}}
	output, allocated := make([]u8, spec.MAX_REPLY, scratch)
	if allocated != nil do fail("allocate fixture output")
	preview, launch: effects.Digest
	if f.cut == "saved" {
		preview = ga.digest({"synthetic-catalog-coordinate"})
		if cmd.mode == .Apply {
			if commitment, ok := ga.bind_saved(&host, cmd, preview, {}, true, a); !ok || commitment == {} do fail("saved bind refused")
			launch = ga.digest({"synthetic-dispatch-coordinate"})
		}
	}
	if f.cut == "saved-reopen" {
		preview = ga.digest({"synthetic-catalog-coordinate"})
		if commitment, ok := ga.bind_saved(&host, cmd, preview, {}, false, a); !ok || commitment == {} do fail("saved reopen refused")
		fmt.println("0 Bound")
		return
	}
	code, outcome := ga.run(&host, cmd, preview, launch, output, a)
	fmt.println(code, outcome.category)
	if outcome.written != 0 do fmt.print(string(output[:outcome.written]))
}
