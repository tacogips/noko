package main

// The test dialer substitutes only the socket address. TLS still verifies the
// production hostname against the per-test trust store, and HTTP Host stays
// fixed by the original URI. This package is never imported by the CLI.

import "core:crypto/cert_store"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:time"
import adapter "../../../odin/adapter"
import mf "../../../odin/modelfetch"
import http "../../../vendor/odin-http-client/odin/http"
import turn "../../../vendor/miko/httpturn"

Fixture :: struct {
	dialer: http.Dialer,
	port: u16,
	dials: int,
}

fixture_dial :: proc(user: rawptr, target: ^http.Target, limits: http.Limits) -> (http.Conn, http.Error, http.Phase) {
	f := (^Fixture)(user)
	f.dials += 1
	if !target.tls || target.host != "openrouter.ai" || target.authority != "openrouter.ai" ||
		target.origin != "/api/v1/models" || target.port != 443 || target.kind != .Dns || target.loopback {
		return {}, .Policy_Denied, .Dial
	}
	local := target^
	local.kind, local.ip4, local.port = .Ip4, {127, 0, 0, 1}, f.port
	return f.dialer.dial(f.dialer.user, &local, limits)
}

plan_model :: proc(model: string) -> bool {
	identity := adapter.Step_Identity{"fixture", "quote", "agent", 1}
	base :: "https://openrouter.ai/api/v1"
	auth, ok := adapter.authorize_http(identity, .OpenRouter, "openrouter", model, base, context.allocator)
	if !ok {return false}
	defer adapter.free_http_authorization(&auth, context.allocator)
	step := adapter.Step{identity = identity, route = .OpenRouter, permission = .Deny_All,
		model = model, prompt = "offline pricing selection"}
	opts := turn.Options{vendor = .OpenRouter, operation = .Turn, grant = {base = base}}
	driver := turn.driver(&opts)
	if adapter.admission_reason(driver, step, &auth, {}, {}, {}, http = true) != .None {return false}
	mismatch := step
	mismatch.model = "fixture/different"
	if adapter.admission_reason(driver, mismatch, &auth, {}, {}, {}, http = true) != .Authorization_Mismatch {
		return false
	}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return false}
	defer virtual.arena_destroy(&arena)
	cfg := adapter.make_session_config(step, {})
	built, err := turn.build_turn(&opts, cfg, adapter.make_turn_input(step), virtual.arena_allocator(&arena), 4096)
	if err.kind != .None || built.target != base + "/chat/completions" {return false}
	fmt.println(string(built.body))
	return true
}

run :: proc() -> int {
	if len(os.args) == 3 && os.args[1] == "plan" {
		return 0 if plan_model(os.args[2]) else 1
	}
	if len(os.args) != 4 {return 2}
	port, ok := strconv.parse_u64(os.args[1])
	if !ok || port == 0 || port > 65535 {return 2}
	store: cert_store.Store
	cert_store.init(&store)
	defer cert_store.destroy(&store)
	trusted: ^cert_store.Store
	if os.args[2] != "-" {
		pem, err := os.read_entire_file(os.args[2], context.allocator)
		if err != nil {return 2}
		defer delete(pem)
		if cert_store.append_pem(&store, pem) != nil {return 2}
		trusted = &store
	}
	f := Fixture{dialer = http.net_dialer(trusted), port = u16(port)}
	q, why := mf.quote_with({route = .OpenRouter, source = .OpenRouter_Api, listed_source = .OpenRouter_Api,
		model = os.args[3], start = time.tick_now(), wall_floor = time.to_unix_seconds(time.now())},
		{&f, fixture_dial}, context.allocator)
	fmt.println(mf.reason_text(why), f.dials)
	if why == .None {fmt.println(mf.rate_amount(&q.input), mf.rate_amount(&q.output))}
	return 0
}

main :: proc() {
	os.exit(run())
}
