#+build darwin
package adapter

// Admission, dispatch and grant ownership of the five local protocol routes.
// Everything here is pure or refused before a driver opens: no process starts.

import "core:testing"
import agent "../../vendor/miko/agent"

@(private = "file")
PROTOCOL_IDENTITY := Step_Identity{"run-1", "protocol", "worker", 1}

@(private = "file")
test_env_entries := [1]agent.Env_Entry{{"HOME", "/x"}}

@(private = "file")
PROTOCOL_ROUTES ::[5]Route{.Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp}

@(private = "file")
good_model :: proc(route: Route) -> string {
	return "openai/gpt-4o" if route == .Pi_Rpc else "gpt-4o"
}

@(private = "file")
protocol_step :: proc(route: Route) -> Step {
	return Step{identity = PROTOCOL_IDENTITY, route = route, permission = .Deny_All, model = good_model(route), prompt = "hello"}
}

@(private = "file")
protocol_launch :: proc() -> Launch {
	return Launch{executable = "/odin/launcher", working_dir = "/odin/work", scratch_root = "/odin/scratch"}
}

@(private = "file")
protocol_auth :: proc(route: Route, model: string) -> Authorization {
	auth, ok := authorize_protocol(PROTOCOL_IDENTITY, route, "/odin/launcher", "/odin/work", "/odin/scratch", model, context.allocator)
	assert(ok)
	return auth
}

@(test)
test_protocol_models :: proc(t: ^testing.T) {
	valid_pi := []string{"openai/gpt-4o", "a/b", "A1.b_c-d:e/F2", "vendor/model:7", "a/-b"}
	invalid_pi := []string{"", "pi", "gpt-4o", "a//b", "/a", "a/", "a/b/c", "-a/b", "a b/c", "a/b\n", "é/x", "muse", "opencode"}
	for m in valid_pi {
		testing.expectf(t, protocol_model_valid(.Pi_Rpc, m), "pi accepts %q", m)
	}
	for m in invalid_pi {
		testing.expectf(t, !protocol_model_valid(.Pi_Rpc, m), "pi refuses %q", m)
	}
	for route in ([4]Route{.Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp}) {
		for m in ([]string{"gpt-4o", "openai/gpt-4o", "model:2", "a.b_c-d", "a//b", "a/b/c", "/a", "a/", ".x", "vend/fake@1:free[x]", "pi"}) {
			testing.expectf(t, protocol_model_valid(route, m), "%v accepts %q", route, m)
		}
		for m in ([]string{"", "-x", "a b", "é", "a\n"}) {
			testing.expectf(t, !protocol_model_valid(route, m), "%v refuses %q", route, m)
		}
		// A route's own default sentinel is never a concrete choice.
		testing.expect_value(t, protocol_model_valid(route, "muse"), route != .Muse_Acp)
		testing.expect_value(t, protocol_model_valid(route, "opencode"), route != .OpenCode_Acp)
	}
	long := make([]u8, MAX_MODEL_BYTES + 1)
	defer delete(long)
	for i in 0 ..< len(long) {
		long[i] = 'a'
	}
	testing.expect(t, protocol_model_valid(.Muse_Acp, string(long[:MAX_MODEL_BYTES])))
	testing.expect(t, !protocol_model_valid(.Muse_Acp, string(long)))
	testing.expect(t, !protocol_model_valid(.Claude_Code, "gpt-4o"))
}

@(test)
test_protocol_profiles :: proc(t: ^testing.T) {
	names := [5]string{"pi-rpc", "cursor-acp", "kiro-acp", "opencode-acp", "muse-acp"}
	for route, i in PROTOCOL_ROUTES {
		got, ok := parse_protocol_profile(names[i])
		testing.expect(t, ok && got == route)
		testing.expect_value(t, protocol_profile_name(route), names[i])
		testing.expect(t, is_protocol_route(route))
	}
	for bad in ([]string{"", "pi", "Pi-Rpc", "pi-rpc ", "antigravity", "claude", "agy", "cursor", "muse"}) {
		_, ok := parse_protocol_profile(bad)
		testing.expectf(t, !ok, "profile %q", bad)
	}
	for route in ([4]Route{.Unspecified, .Claude_Code, .Codex, .Antigravity}) {
		testing.expect(t, !is_protocol_route(route))
		testing.expect_value(t, protocol_profile_name(route), "")
	}
	// No renumbering: the earlier routes keep their values.
	testing.expect_value(t, u8(Route.Claude_Code), 1)
	testing.expect_value(t, u8(Route.Codex), 2)
	testing.expect_value(t, u8(Route.Antigravity), 3)
}

@(test)
test_protocol_dispatch_is_unique :: proc(t: ^testing.T) {
	want_vendor := [5]agent.Vendor{.PiRpc, .CursorAcp, .KiroAcp, .OpenCodeAcp, .MuseAcp}
	for route, i in PROTOCOL_ROUTES {
		auth := protocol_auth(route, good_model(route))
		defer free_protocol_authorization(&auth, context.allocator)
		plan := plan_protocol(protocol_step(route), &auth, protocol_launch(), {}, {})
		testing.expect_value(t, plan.reason, Reason.None)
		testing.expect_value(t, plan.vendor, want_vendor[i])
		testing.expect_value(t, plan.driver, Protocol_Driver.Pi_Rpc if route == .Pi_Rpc else Protocol_Driver.Acp)
		testing.expect_value(t, plan.model, good_model(route))
		vendor, driver, ok := protocol_vendor(route)
		testing.expect(t, ok && vendor == want_vendor[i] && driver == plan.driver)
		// Planning reads the grant; it never spends it.
		testing.expect_value(t, auth.state, Auth_State.Fresh)
	}
	for route in ([4]Route{.Unspecified, .Claude_Code, .Codex, .Antigravity}) {
		_, driver, ok := protocol_vendor(route)
		testing.expect(t, !ok && driver == .None)
	}
}

@(test)
test_protocol_refusals_dispatch_nothing :: proc(t: ^testing.T) {
	for route in PROTOCOL_ROUTES {
		other := Route.Muse_Acp if route != .Muse_Acp else Route.Pi_Rpc
		Mutation :: struct {
			name:   string,
			want:   Reason,
			edit:   proc(step: ^Step, launch: ^Launch),
		}
		mutations := []Mutation {
			{"permission unspecified", .Permission_Required, proc(s: ^Step, l: ^Launch) { s.permission = .Unspecified }},
			{"permission escalated", .Permission_Escalation, proc(s: ^Step, l: ^Launch) { raw: u8 = 9; s.permission = transmute(Permission)raw }},
			{"tools", .Tools_Unavailable, proc(s: ^Step, l: ^Launch) { s.tools = .WebSearch }},
			{"effort none", .Unsupported_Feature, proc(s: ^Step, l: ^Launch) { s.effort = .None }},
			{"effort medium", .Unsupported_Feature, proc(s: ^Step, l: ^Launch) { s.effort = .Medium }},
			{"effort invalid", .Unsupported_Feature, proc(s: ^Step, l: ^Launch) { raw: u8 = 200; s.effort = transmute(agent.Effort)raw }},
			{"feature", .Unsupported_Feature, proc(s: ^Step, l: ^Launch) { s.requested = {.Session_Resume} }},
			{"system prompt", .Unsupported_Feature, proc(s: ^Step, l: ^Launch) { s.system_prompt = "x" }},
			{"trusted profile", .Unsupported_Feature, proc(s: ^Step, l: ^Launch) { l.trusted_profile = true }},
			{"blank prompt", .Invalid_Prompt, proc(s: ^Step, l: ^Launch) { s.prompt = " \n" }},
			{"nul prompt", .Invalid_Prompt, proc(s: ^Step, l: ^Launch) { s.prompt = "a\x00b" }},
			{"model default", .Invalid_Model, proc(s: ^Step, l: ^Launch) {
				#partial switch s.route {
				case .Muse_Acp: s.model = "muse"
				case .OpenCode_Acp: s.model = "opencode"
				case .Pi_Rpc: s.model = "pi"
				case: s.model = "-x"
				}
			}},
			{"model empty", .Invalid_Model, proc(s: ^Step, l: ^Launch) { s.model = "" }},
			{"model differs", .Authorization_Mismatch, proc(s: ^Step, l: ^Launch) { s.model = "openai/gpt-other" if s.route == .Pi_Rpc else "gpt-other" }},
			{"environment", .Environment_Not_Allowed, proc(s: ^Step, l: ^Launch) { l.env = test_env_entries[:] }},
			{"executable differs", .Authorization_Mismatch, proc(s: ^Step, l: ^Launch) { l.executable = "/odin/other" }},
			{"scratch differs", .Authorization_Mismatch, proc(s: ^Step, l: ^Launch) { l.scratch_root = "/odin/elsewhere" }},
			{"limits", .Invalid_Limits, proc(s: ^Step, l: ^Launch) {}},
		}
		for m in mutations {
			auth := protocol_auth(route, good_model(route))
			defer free_protocol_authorization(&auth, context.allocator)
			step := protocol_step(route)
			launch := protocol_launch()
			m.edit(&step, &launch)
			limits := Limits{}
			if m.want == .Invalid_Limits {
				limits.deadline_ms = MAX_DEADLINE_MS + 1
			}
			plan := plan_protocol(step, &auth, launch, limits, {})
			testing.expectf(t, plan.reason == m.want, "%v %s: %v", route, m.name, plan.reason)
			testing.expectf(t, plan.driver == .None && plan.vendor == .ClaudeCode && plan.model == "", "%v %s: refusal carries a dispatch", route, m.name)
		}
		// Grant mismatches.
		auth := protocol_auth(other, "gpt-4o")
		defer free_protocol_authorization(&auth, context.allocator)
		plan := plan_protocol(protocol_step(route), &auth, protocol_launch(), {}, {})
		testing.expect_value(t, plan.reason, Reason.Authorization_Mismatch)
		step := protocol_step(route)
		plain := Authorization{identity = PROTOCOL_IDENTITY, route = route, permission = .Deny_All, state = .Fresh}
		testing.expect_value(t, plan_protocol(step, &plain, protocol_launch(), {}, {}).reason, Reason.Authorization_Mismatch)
		borrowed := plain
		borrowed.model_grant = "gpt-4o"
		testing.expect_value(t, plan_protocol(step, &borrowed, protocol_launch(), {}, {}).reason, Reason.Authorization_Mismatch)
		cancel := agent.Cancel{requested = proc(_: rawptr) -> bool { return true }}
		own := protocol_auth(route, good_model(route))
		defer free_protocol_authorization(&own, context.allocator)
		testing.expect_value(t, plan_protocol(step, &own, protocol_launch(), {}, cancel).reason, Reason.Cancelled)
	}
}

@(test)
test_protocol_path_rules :: proc(t: ^testing.T) {
	testing.expect(t, protocol_paths_clean("/a/launcher", "/a/work", "/a/scratch"))
	bad := [][3]string {
		{"launcher", "/a/work", "/a/scratch"},
		{"/a/launcher", "work", "/a/scratch"},
		{"/a/launcher", "/a/work", ""},
		{"/a/work/launcher", "/a/work", "/a/scratch"},
		{"/a/scratch/launcher", "/a/work", "/a/scratch"},
		{"/a/work", "/a/work", "/a/scratch"},
		{"/a/launcher", "/a/work", "/a/work"},
		{"/a/launcher", "/a/work", "/a/work/inner"},
		{"/a/launcher", "/a/work/inner", "/a/work"},
		{"/a/launcher", "/a/work/", "/a/scratch"},
		{"/a/launcher", "/a/./work", "/a/scratch"},
		{"/a/launcher", "/a/work", "/a/../scratch"},
		{"/a//launcher", "/a/work", "/a/scratch"},
		{"/a/launcher\n", "/a/work", "/a/scratch"},
	}
	for c in bad {
		testing.expectf(t, !protocol_paths_clean(c[0], c[1], c[2]), "%q", c)
	}
}

@(test)
test_protocol_grant_is_owned :: proc(t: ^testing.T) {
	exe := make([]u8, len("/odin/launcher"))
	defer delete(exe)
	copy(exe, "/odin/launcher")
	auth, ok := authorize_protocol(PROTOCOL_IDENTITY, .Cursor_Acp, string(exe), "/odin/work", "/odin/scratch", "gpt-4o", context.allocator)
	testing.expect(t, ok && auth.state == .Fresh && auth.protocol.owned)
	defer free_protocol_authorization(&auth, context.allocator)
	for i in 0 ..< len(exe) {
		exe[i] = 'X'
	}
	testing.expect_value(t, auth.protocol.executable, "/odin/launcher")
	testing.expect_value(t, auth.protocol.model, "gpt-4o")
	// A non-protocol route can never be granted, and its value cannot dispatch.
	for route in ([4]Route{.Unspecified, .Claude_Code, .Codex, .Antigravity}) {
		bad, bad_ok := authorize_protocol(PROTOCOL_IDENTITY, route, "/a", "/b", "/c", "m", context.allocator)
		testing.expect(t, !bad_ok && bad.state == .Spent && !bad.protocol.owned)
	}
	free_protocol_authorization(&auth, context.allocator)
	testing.expect(t, !auth.protocol.owned && auth.protocol.executable == "")
}

@(test)
test_protocol_admission_is_not_reachable_from_other_entries :: proc(t: ^testing.T) {
	step := protocol_step(.Pi_Rpc)
	auth := protocol_auth(.Pi_Rpc, good_model(.Pi_Rpc))
	defer free_protocol_authorization(&auth, context.allocator)
	scripted := agent.Script{}
	driver := agent.scripted_driver(&scripted)
	// Without the protocol entry flag a protocol route is refused for every driver.
	reason := admission_reason(driver, step, &auth, protocol_launch(), {}, {})
	testing.expect_value(t, reason, Reason.Unsupported_Route)
	reason = admission_reason(driver, step, &auth, protocol_launch(), {}, {}, true)
	testing.expect_value(t, reason, Reason.Unsupported_Route)
	reason = admission_reason(driver, step, &auth, protocol_launch(), {}, {}, false, true)
	testing.expect_value(t, reason, Reason.None)
	// A protocol grant on any other route is a mismatch.
	claude := Step{identity = PROTOCOL_IDENTITY, route = .Claude_Code, permission = .Deny_All, prompt = "hello"}
	stolen := Authorization{identity = PROTOCOL_IDENTITY, route = .Claude_Code, permission = .Deny_All, state = .Fresh, protocol = auth.protocol}
	env := [?]agent.Env_Entry{{"HOME", "/x"}, {"PATH", "/usr/bin:/bin"}}
	reason = admission_reason(driver, claude, &stolen, Launch{executable = "/c", working_dir = "/w", env = env[:]}, {}, {})
	testing.expect_value(t, reason, Reason.Authorization_Mismatch)
}

@(test)
test_protocol_entry_consumes_a_refused_grant :: proc(t: ^testing.T) {
	// Refused before a driver opens, so no process starts. The grant is still spent.
	for route in PROTOCOL_ROUTES {
		auth := protocol_auth(route, good_model(route))
		defer free_protocol_authorization(&auth, context.allocator)
		step := protocol_step(route)
		step.effort = .Medium
		out := run_protocol_step(step, &auth, {}, {}, {}, context.allocator)
		testing.expect_value(t, out.reason, Reason.Unsupported_Feature)
		testing.expect(t, out.counts.opens == 0 && out.counts.prompts == 0 && out.counts.closes == 0)
		testing.expect_value(t, auth.state, Auth_State.Spent)
		free_step_outcome(&out, context.allocator)
		again := run_protocol_step(protocol_step(route), &auth, {}, {}, {}, context.allocator)
		testing.expect_value(t, again.reason, Reason.Duplicate_Dispatch)
		testing.expect(t, again.counts.opens == 0)
		free_step_outcome(&again, context.allocator)
	}
	// A route outside the five has no driver at this entry.
	auth := protocol_auth(.Pi_Rpc, good_model(.Pi_Rpc))
	defer free_protocol_authorization(&auth, context.allocator)
	wrong_route := protocol_step(.Pi_Rpc)
	wrong_route.route = .Claude_Code
	out := run_protocol_step(wrong_route,&auth, {}, {}, {}, context.allocator)
	testing.expect_value(t, out.reason, Reason.Invalid_Driver)
	testing.expect(t, out.counts.opens == 0)
	free_step_outcome(&out, context.allocator)
}
