// An external, offline consumer of the shared HTTP Turn profile rules. It uses
// only public procedures of turnprofile, httpturns, adapter and agentpolicy and
// compares the new value-only rules with the old adapter predicates. It reads no
// file, environment or network and prints one line on success.
package main

import "core:fmt"
import "core:os"
import adapter "../../odin/adapter"
import ap "../../odin/agentpolicy"
import httpturns "../../odin/httpturns"
import tp "../../odin/turnprofile"

failures := 0

check :: proc(ok: bool, what: string) {
	if !ok {
		failures += 1
		fmt.eprintln("FAIL:", what)
	}
}

routes :: [5]adapter.Route{.Cursor_Api, .OpenAi, .Anthropic, .Gemini, .OpenRouter}

// Every byte at the first and second position and around slashes.
model_differential :: proc() -> int {
	n := 0
	for route in routes {
		p := httpturns.profile_of_route(route)
		check(p != .None, "profile of route")
		for b in 0 ..< 256 {
			one := [1]u8{u8(b)}
			two := [2]u8{'a', u8(b)}
			three := [3]u8{'a', '/', u8(b)}
			for s in ([3]string{string(one[:]), string(two[:]), string(three[:])}) {
				check(tp.model_valid(p, s) == adapter.http_model_valid(route, s), "model grammar")
				n += 1
			}
		}
		for s in ([]string{"", ".", "..", "a/..", "a//b", "a/b/", "m-1", "vendor/m.1_x"}) {
			check(tp.model_valid(p, s) == adapter.http_model_valid(route, s), "model corpus")
			n += 1
		}
	}
	return n
}

// A limit set that the policy admits can never be refused by the adapter after
// the lifecycle charged the dispatch.
limits_differential :: proc() -> int {
	n := 0
	ms := [?]u64{0, 1, 300000, 300001}
	stream := [?]u64{0, 1, 2, 8191, 8192, 65536, 1048576, 1048577}
	result := [?]u64{0, 1, 4096, 4097, 65536, 65537}
	events := [?]u32{0, 1, 4096, 4097}
	for a in ms {
		for b in stream {
			for c in result {
				for d in events {
					lim := tp.Limits{a, b, c, d}
					if tp.http_limits_valid(lim) {
						_, ok := adapter.resolve_limits({deadline_ms = a, max_stream_bytes = b, max_result_bytes = c, max_events = d})
						check(ok, "admitted limits must resolve in the adapter")
					}
					n += 1
				}
			}
		}
	}
	return n
}

control :: proc(vendor: string) -> (r: ap.Request, p: ap.Policy, l: ap.Launcher, w: ap.Workspace, lim: ap.Limits) {
	base := tp.base_of(tp.profile_of(vendor))
	lim = {10000, 8192, 4096, 20}
	r = {attempt = {1, 2, 3, 4, 5, 6}, vendor = vendor, model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All, endpoint = base}
	permit := ap.Http_Permit{true, base}
	l = {id = 20, revision = 3, vendor = vendor, model = r.model, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = lim, http = permit}
	w = {id = 10, revision = 4, launcher_id = 20, isolated = true, operations = {.Turn}, outputs = {.Text}, ceilings = lim, http = permit}
	p = {consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, operations = {.Turn}, outputs = {.Text}, ceilings = lim, http = permit}
	return
}

// Pair each denial with the passing control, one field at a time.
policy_controls :: proc() -> int {
	n := 0
	for route in routes {
		name := adapter.http_provider_name(route)
		r, p, l, w, lim := control(name)
		got, reason := ap.resolve(r, p, l, w, lim)
		check(reason == .None, "control resolves")
		g: ap.Grant
		check(ap.grant_issue(&g, got, 1) == .Ok, "control issues")
		check(ap.grant_issue(&g, got, 2) == .Duplicate, "no second issue")
		n += 3

		r2, p2, l2, w2, lim2 := control(name)
		w2.http.allow = false
		_, reason = ap.resolve(r2, p2, l2, w2, lim2)
		check(reason == .Denied, "workspace network permission")
		r2, p2, l2, w2, lim2 = control(name)
		l2.http.endpoint = ""
		_, reason = ap.resolve(r2, p2, l2, w2, lim2)
		check(reason == .Denied, "launcher destination")
		r2, p2, l2, w2, lim2 = control(name)
		lim2.result_bytes = 4097
		lim2.stream_bytes = 1048576
		_, reason = ap.resolve(r2, p2, l2, w2, lim2)
		check(reason == .Invalid_Input, "result above host ceiling")
		r2, p2, l2, w2, lim2 = control(name)
		r2.output = .Approved
		p2.request = r2
		_, reason = ap.resolve(r2, p2, l2, w2, lim2)
		check(reason == .Unsupported_Feature, "approved output")
		// Cursor CLI and ACP never take an HTTP endpoint.
		for local in ([2]string{"cursor", "cursor-acp"}) {
			r2, p2, l2, w2, lim2 = control(name)
			r2.vendor = local
			_, reason = ap.resolve(r2, p2, l2, w2, lim2)
			check(reason == .Invalid_Request, "local vendor with endpoint")
			n += 1
		}
		n += 4
	}
	return n
}

main :: proc() {
	a := model_differential()
	b := limits_differential()
	c := policy_controls()
	if failures != 0 {
		os.exit(1)
	}
	fmt.printfln("turnprofile consumer matched %d model, %d limit and %d policy checks", a, b, c)
}
