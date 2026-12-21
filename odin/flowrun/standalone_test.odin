package flowrun

import "core:testing"

@(private = "file")
parse :: proc(args: ..string) -> (Request, Code) {
	return decide_standalone(args)
}

@(test)
standalone_codex_row_parses_to_a_tagged_grant :: proc(t: ^testing.T) {
	req, code := parse("--authorize-launch", "--codex", "/x/codex", "--trusted-profile", "--workdir", "/w",
		"--home", "/w/h", "--node", "n", "--model", "gpt-6.3-astra", "/f.json")
	testing.expect_value(t, code, Code.None)
	g := req.grant
	testing.expect(t, req.has_grant && g.standalone.active, "tagged")
	testing.expect_value(t, g.route, Grant_Route.Codex)
	testing.expect_value(t, g.standalone.node_id, "n")
	testing.expect(t, g.effort_medium && g.child_per_dispatch, "durable codex tuple")
	testing.expect(t, grant_valid(&g), "valid")
}

@(test)
standalone_agy_row_needs_the_agy_name_and_its_model :: proc(t: ^testing.T) {
	_, code := parse("--authorize-launch", "--antigravity", "/x/agy", "--workdir", "/w", "--scratch-root", "/s",
		"--node", "n", "--model", "gemini-4-neon", "/f.json")
	testing.expect_value(t, code, Code.None)
	_, code = parse("--authorize-launch", "--antigravity", "/x/other", "--workdir", "/w", "--scratch-root", "/s",
		"--node", "n", "--model", "gemini-4-neon", "/f.json")
	testing.expect_value(t, code, Code.Usage)
	_, code = parse("--authorize-launch", "--antigravity", "/x/agy", "--workdir", "/w", "--scratch-root", "/s",
		"--node", "n", "--model", "gemini-4-other", "/f.json")
	testing.expect_value(t, code, Code.Usage)
}

@(test)
standalone_protocol_rows_keep_the_model_out_of_the_legacy_field :: proc(t: ^testing.T) {
	cases := [5][3]string {
		{"pi-rpc", "openai/gpt-test", "x"},
		{"cursor-acp", "cursor-model-1", "x"},
		{"kiro-acp", "kiro-model:2", "x"},
		{"opencode-acp", "opencode/model-3", "x"},
		{"muse-acp", "muse-model.4", "x"},
	}
	for c in cases {
		req, code := parse("--authorize-launch", "--protocol", c[0], "--grant-launcher", c[0], "--executable", "/x/p",
			"--workdir", "/w", "--scratch-root", "/s", "--node", "n", "--model", c[1], "--grant-model", c[1], "/f.json")
		testing.expect_value(t, code, Code.None)
		testing.expect_value(t, req.grant.model, "")
		testing.expect_value(t, req.grant.standalone.model, c[1])
		testing.expect_value(t, req.grant.home, "/s")
		testing.expect(t, grant_valid(&req.grant), "valid")
	}
}

@(test)
standalone_rejects_missing_unknown_mixed_and_foreign_options :: proc(t: ^testing.T) {
	base := []string{"--authorize-launch", "--protocol", "pi-rpc", "--grant-launcher", "pi-rpc", "--executable", "/x/p",
		"--workdir", "/w", "--scratch-root", "/s", "--node", "n", "--model", "a/b", "--grant-model", "a/b"}
	bad := make([dynamic][]string, context.temp_allocator)
	// Missing consent, workdir, node, model, grant model, launcher and executable.
	for drop in ([]string{"--authorize-launch", "--workdir", "--node", "--model", "--grant-model", "--grant-launcher", "--executable", "--scratch-root"}) {
		args := make([dynamic]string, context.temp_allocator)
		i := 0
		for i < len(base) {
			one := base[i] == "--authorize-launch"
			if base[i] == drop {
				i += 1 if one else 2
				continue
			}
			append(&args, base[i])
			if !one {
				append(&args, base[i + 1])
			}
			i += 1 if one else 2
		}
		append(&args, "/f.json")
		append(&bad, args[:])
	}
	for args in bad {
		_, code := decide_standalone(args)
		testing.expect_value(t, code, Code.Usage)
	}
	tail := []string{"/f.json"}
	mk :: proc(more, last, head: []string) -> []string {
		out := make([dynamic]string, context.temp_allocator)
		append(&out, ..head)
		append(&out, ..more)
		append(&out, ..last)
		return out[:]
	}
	// Mixed selectors, a foreign option, an unknown profile, a different launcher,
	// different models, a default model and a late flag.
	for extra in ([][]string{
		{"--claude", "/x/c", "--home", "/h"},
		{"--codex", "/x/codex"},
		{"--home", "/h"},
		{"--trusted-profile"},
	}) {
		_, code := decide_standalone(mk(extra, tail, base))
		testing.expect_value(t, code, Code.Usage)
	}
	for variant in ([][]string{
		{"--authorize-launch", "--protocol", "pi-RPC", "--grant-launcher", "pi-RPC", "--executable", "/x/p", "--workdir", "/w", "--scratch-root", "/s", "--node", "n", "--model", "a/b", "--grant-model", "a/b", "/f.json"},
		{"--authorize-launch", "--protocol", "pi-rpc", "--grant-launcher", "kiro-acp", "--executable", "/x/p", "--workdir", "/w", "--scratch-root", "/s", "--node", "n", "--model", "a/b", "--grant-model", "a/b", "/f.json"},
		{"--authorize-launch", "--protocol", "pi-rpc", "--grant-launcher", "pi-rpc", "--executable", "/x/p", "--workdir", "/w", "--scratch-root", "/s", "--node", "n", "--model", "a/b", "--grant-model", "a/c", "/f.json"},
		{"--authorize-launch", "--protocol", "pi-rpc", "--grant-launcher", "pi-rpc", "--executable", "/x/p", "--workdir", "/w", "--scratch-root", "/s", "--node", "n", "--model", "pi", "--grant-model", "pi", "/f.json"},
		{"--authorize-launch", "--protocol", "pi-rpc", "--grant-launcher", "pi-rpc", "--executable", "/x/p", "--workdir", "/w", "--scratch-root", "/s", "--node", "n", "--model", "noslash", "--grant-model", "noslash", "/f.json"},
		{"--authorize-launch", "--protocol", "pi-rpc", "--grant-launcher", "pi-rpc", "--executable", "/x/p", "--workdir", "/w", "--scratch-root", "/w/s", "--node", "n", "--model", "a/b", "--grant-model", "a/b", "/f.json"},
		{"--authorize-launch", "--protocol", "pi-rpc", "--grant-launcher", "pi-rpc", "--executable", "/w/p", "--workdir", "/w", "--scratch-root", "/s", "--node", "n", "--model", "a/b", "--grant-model", "a/b", "/f.json"},
		{"--authorize-launch", "--protocol", "pi-rpc", "--grant-launcher", "pi-rpc", "--executable", "/x/p", "--workdir", "/w", "--scratch-root", "/s", "--node", "n", "--model", "a/b", "--grant-model", "a/b", "/f.json", "--node", "n"},
		{"--authorize-launch", "--protocol", "pi-rpc", "--protocol", "pi-rpc", "--grant-launcher", "pi-rpc", "--executable", "/x/p", "--workdir", "/w", "--scratch-root", "/s", "--node", "n", "--model", "a/b", "--grant-model", "a/b", "/f.json"},
	}) {
		_, code := decide_standalone(variant)
		testing.expect_value(t, code, Code.Usage)
	}
}

@(test)
strict_entry_never_accepts_new_selectors :: proc(t: ^testing.T) {
	_, code := decide([]string{"--authorize-launch", "--codex", "/x/codex", "--trusted-profile", "--workdir", "/w",
		"--home", "/w/h", "--node", "n", "--model", "gpt-6.3-astra", "/f.json"})
	testing.expect_value(t, code, Code.Usage)
	req, code2 := decide([]string{"--authorize-launch", "--claude", "/x/c", "--workdir", "/w", "--home", "/h", "/f.json"})
	testing.expect_value(t, code2, Code.None)
	testing.expect(t, !req.grant.standalone.active, "claude is never tagged")
	// The positional entry still reads the legacy Claude row identically.
	req2, code3 := decide_standalone([]string{"--authorize-launch", "--claude", "/x/c", "--workdir", "/w", "--home", "/h", "--model", "m1", "/f.json"})
	testing.expect_value(t, code3, Code.None)
	testing.expect_value(t, req2.grant.model, "m1")
	testing.expect(t, !req2.grant.standalone.active && req2.grant.route == .Claude_Code, "legacy row")
}

@(test)
selection_needs_exactly_one_eligible_offer_and_one_node :: proc(t: ^testing.T) {
	o := Offer{route = .Codex, complete = true, model = STANDALONE_CODEX_MODEL, node_id = "n"}
	r, ok := standalone_select([]Offer{o}, []string{"n", "n"})
	testing.expect(t, ok && r == .Codex, "single eligible")
	_, ok = standalone_select({}, []string{"n"})
	testing.expect(t, !ok, "no offer")
	_, ok = standalone_select([]Offer{o, o}, []string{"n"})
	testing.expect(t, !ok, "two offers never pick the first")
	_, ok = standalone_select([]Offer{o}, []string{"n", "m"})
	testing.expect(t, !ok, "a later node differs")
	_, ok = standalone_select([]Offer{o}, {})
	testing.expect(t, !ok, "no agent node")
	bad := o
	bad.model = "gpt-6.3-astra "
	_, ok = standalone_select([]Offer{bad}, []string{"n"})
	testing.expect(t, !ok, "no trimming")
	bad = o
	bad.complete = false
	_, ok = standalone_select([]Offer{bad}, []string{"n"})
	testing.expect(t, !ok, "incomplete")
	swapped := Offer{route = .Cursor_Acp, complete = true, launcher = "kiro-acp", model = "m", grant_model = "m", node_id = "n"}
	_, ok = standalone_select([]Offer{swapped}, []string{"n"})
	testing.expect(t, !ok, "swapped acp launcher")
}

@(test)
admission_and_effect_identity_follow_the_bound_node :: proc(t: ^testing.T) {
	req, _ := parse("--authorize-launch", "--antigravity", "/x/agy", "--workdir", "/w", "--scratch-root", "/s",
		"--node", "n", "--model", "gemini-4-neon", "/f.json")
	g := req.grant
	testing.expect(t, standalone_admit(&g, []string{"n"}), "same node")
	testing.expect(t, !standalone_admit(&g, []string{"n", "o"}), "second node denied before the first effect")
	testing.expect(t, !standalone_admit(&g, {}), "no agent step")
	testing.expect(t, standalone_effect_ok(&g, Effect{kind = .Agent, node_id = "n"}), "bound")
	testing.expect(t, !standalone_effect_ok(&g, Effect{kind = .Agent, node_id = "o"}), "other node")
	legacy := Grant{executable = "/e", working_dir = "/w", home = "/h"}
	testing.expect(t, standalone_effect_ok(&legacy, Effect{kind = .Agent, node_id = "any"}), "legacy unchanged")
	testing.expect(t, !standalone_admit(&legacy, []string{"n"}), "legacy is not standalone")
}

@(test)
grant_validity_rejects_forged_standalone_shapes :: proc(t: ^testing.T) {
	g := Grant{executable = "/x/p", working_dir = "/w", home = "/s", route = .Pi_Rpc, child_per_dispatch = true,
		standalone = Standalone{active = true, node_id = "n", model = "a/b"}}
	testing.expect(t, grant_valid(&g), "reference")
	bad := g
	bad.standalone.active = false
	testing.expect(t, !grant_valid(&bad), "protocol route needs the tag")
	bad = g
	bad.model = "a"
	testing.expect(t, !grant_valid(&bad), "legacy model must stay empty")
	bad = g
	bad.standalone.model = "pi"
	testing.expect(t, !grant_valid(&bad), "default model")
	bad = g
	bad.standalone.node_id = ""
	testing.expect(t, !grant_valid(&bad), "node required")
	bad = g
	bad.child_per_dispatch = false
	testing.expect(t, !grant_valid(&bad), "children required")
	claude := Grant{executable = "/e", working_dir = "/w", home = "/h", standalone = Standalone{active = true, node_id = "n"}}
	testing.expect(t, !grant_valid(&claude), "claude is never standalone")
	durable := Grant{executable = "/e", working_dir = "/w", home = "/r", model = "gpt-6.3-astra", route = .Codex,
		child_per_dispatch = true, effort_medium = true}
	testing.expect(t, grant_valid(&durable), "durable codex grant unchanged")
}
