#+test
#+build darwin
package runhost

// The permission rules of docs/migration/noko-step-union.md section 5. Expected
// values are literal tables and the digests of section 12.

import "core:slice"
import "core:testing"
import fr "../flowrun"
import sg "../stepgrant"
import statestep "../statestep"

// The seal a request would store. Zero when the value is not canonical.
@(private)
seal_of_request :: proc(req: Request, endpoint := "", targets: [][32]u8 = nil) -> [32]u8 {
	req := req
	scratch: Grant_Scratch
	grant := request_grant(&req, request_given(&req, false), endpoint, targets, &scratch)
	value, ok := sg.seal(&grant)
	return value if ok else [32]u8{}
}

@(private="file")
nibbles :: proc(s: string) -> (out: [32]u8) {
	value :: proc(c: u8) -> u8 {return c - '0' if c <= '9' else c - 'a' + 10}
	for i in 0 ..< 32 {out[i] = value(s[2 * i]) << 4 | value(s[2 * i + 1])}
	return
}

@(test)
every_kind_names_its_authority :: proc(t: ^testing.T) {
	Row :: struct {kind: fr.Node_Kind, authority: sg.Authority, has: bool}
	rows := [?]Row {
		{.Literal, {}, false},
		{.Pass, {}, false},
		{.Fail, {}, false},
		{.Agent, .Agent, true},
		{.Command, .Command, true},
		{.Sleep, {}, false},
		{.Data, {}, false},
		{.Records, .Records, true},
		{.Plugin, .Plugin, true},
		{.Container, .Container, true},
		{.Workflow, {}, false},
		{.Git, .Git, true},
	}
	testing.expect_value(t, len(rows), len(fr.Node_Kind))
	for row in rows {
		authority, has := kind_authority(row.kind)
		testing.expectf(t, has == row.has && (!has || authority == row.authority), "%v", row.kind)
	}
}

@(test)
one_switch_decides_who_may_start :: proc(t: ^testing.T) {
	s := new(Session)
	defer free(s)
	for kind in ([]fr.Node_Kind{.Literal, .Pass, .Fail, .Sleep, .Data}) {
		testing.expectf(t, step_authority(s, kind, 0, false), "%v needs none", kind)
	}
	testing.expect(t, step_authority(s, .Agent, 0, true))
	testing.expect(t, !step_authority(s, .Agent, 0, false))
	Row :: struct {kind: fr.Node_Kind, bit: sg.Authority}
	rows := [?]Row{{.Command, .Command}, {.Records, .Records}, {.Plugin, .Plugin}, {.Container, .Container}}
	for row in rows {
		for other in rows {
			s.authority = {other.bit}
			testing.expectf(t, step_authority(s, row.kind, 0, true) == (row.bit == other.bit), "%v with %v", row.kind, other.bit)
		}
		s.authority = {}
		testing.expectf(t, !step_authority(s, row.kind, 0, true), "%v without", row.kind)
	}
	// Git needs its bit and, without an admitted plan, nothing starts at all.
	s.authority = {}
	testing.expect(t, !step_authority(s, .Git, 0, true))
	s.authority = {.Git, .Git_Push}
	testing.expect(t, !step_authority(s, .Git, 0, true))
	testing.expect(t, !step_authority(s, .Workflow, 0, true))
	s.calls.granted = true
	testing.expect(t, step_authority(s, .Workflow, 0, false))
}

@(test)
base_seals_are_unchanged :: proc(t: ^testing.T) {
	agent := fr.Grant{executable = "/bin/agent", working_dir = "/w", home = "/h", model = "m"}
	testing.expect(t, seal_of_request({}) == nibbles("6e340b9cffb37a989ca544e6bb780a2c78901d3fb33738768511a30617afa01d"))
	testing.expect(t, seal_of_request({has_grant = true, grant = agent}) ==
		nibbles("6776046fe4b19dba890deb6542772f2f9f0a54d6845a3cb5e20ea84004845d23"))
	testing.expect(t, seal_of_request({has_grant = true, grant = agent, commands = true, command_dir = "/c"}) ==
		nibbles("3c624cd8619e4c9d97560f813b5e2b6a52da36587f6828300a8f6a0812c3830d"))
	testing.expect(t, seal_of_request({commands = true, command_dir = "/c"}) ==
		nibbles("e0ae855fd06d0d3786dcb4bb95d91be46e9beb0f175df8656c50708f37b1b659"))
}

// The ordinals are stored in the records section of a grant.
@(test)
allowance_kinds_are_pinned :: proc(t: ^testing.T) {
	testing.expect_value(t, u8(statestep.Allow_Kind.Kv), u8(0))
	testing.expect_value(t, u8(statestep.Allow_Kind.Cache), u8(1))
	testing.expect_value(t, u8(statestep.Allow_Kind.Memory), u8(2))
	testing.expect_value(t, u8(statestep.Allow_Kind.Maintain), u8(3))
}

@(test)
combined_options_fit_the_buffers :: proc(t: ^testing.T) {
	head := []string{"--store", "/s", "--run-id", "7"}
	state := []string {
		"--state", "/st",
		"--state-allow", "kv:a", "--state-allow", "kv:b", "--state-allow", "kv:c", "--state-allow", "kv:d",
		"--state-allow", "kv:e", "--state-allow", "kv:f", "--state-allow", "kv:g", "--state-allow", "kv:h",
	}
	steps := []string {
		"--workflows", "/defs", "--git-repo", "/r", "--allow-git-commit", "--allow-git-push", "--containers",
		"--plugins", "/p", "--commands", "/c",
	}
	agent := []string {
		"--claude", "/bin/agent", "--workdir", "/w", "--home", "/h", "--model", "m", "--authorize-launch",
		"--max-steps", "5", "--deadline-ms", "1000", "plan.json",
	}
	testing.expect_value(t, len(state) + len(steps) + len(agent), 43)
	args := slice.concatenate([][]string{head, state, steps, agent}, context.temp_allocator)
	req, kind := parse_request("run", args)
	testing.expect_value(t, kind, Parse_Kind.Ok)
	testing.expect(t, req.workflows && req.containers && req.plugins && req.commands && req.state && req.has_grant)
	testing.expect(t, req.git.on && req.git.push && req.state_grant.n == 8 && req.file == "plan.json")
	more := slice.concatenate([][]string{args, {"extra"}}, context.temp_allocator)
	_, refused := parse_request("run", more)
	testing.expect_value(t, refused, Parse_Kind.Usage)
}

@(test)
request_given_counts_every_mode :: proc(t: ^testing.T) {
	Row :: struct {req: Request, typed: bool, want: sg.Needs}
	rows := [?]Row {
		{{}, false, {}},
		{{has_grant = true}, false, {.Agent}},
		{{profile_mode = true}, false, {.Agent}},
		{{}, true, {.Agent}},
		{{commands = true}, false, {.Command}},
		{{state = true}, false, {.Records}},
		{{plugins = true}, false, {.Plugin}},
		{{containers = true}, false, {.Container}},
		{{git = {on = true}}, false, {.Git}},
		{{git = {on = true, push = true}}, false, {.Git, .Git_Push}},
		{{git = {push = true}}, false, {}},
	}
	for row, i in rows {
		req := row.req
		testing.expectf(t, request_given(&req, row.typed) == row.want, "row %d", i)
	}
}

@(test)
only_a_plain_request_matches_a_seal :: proc(t: ^testing.T) {
	good := Request{has_grant = true, grant = {executable = "/bin/agent", working_dir = "/w", home = "/h", model = "m"}}
	testing.expect(t, plain_request(&good))
	none: Request
	testing.expect(t, plain_request(&none))
	allowed := good
	allowed.allow_model = "other"
	testing.expect(t, !plain_request(&allowed))
	profile := good
	profile.profile_mode = true
	testing.expect(t, !plain_request(&profile))
	invalid := good
	invalid.grant.executable = ""
	testing.expect(t, !plain_request(&invalid))
}

@(test)
resume_gate_decides_continue_and_waits :: proc(t: ^testing.T) {
	Row :: struct {
		op:      Operation,
		given:   sg.Needs,
		verdict: sg.Verdict,
		launches, pending, safety: bool,
		want:    Resume_Gate,
	}
	A :: sg.Needs{.Agent}
	rows := [?]Row {
		// Continue always launches, so a stop-only verdict is a refusal.
		{.Continue, A, .Granted, true, true, false, .Proceed},
		{.Continue, A, .Granted, false, true, false, .Refuse},
		{.Continue, {}, .Stop_Only, true, true, true, .Refuse},
		{.Continue, {}, .Refused, true, true, false, .Refuse},
		// A pending wait is redisplayed without a grant or with the right one.
		{.Resume, {}, .Refused, true, true, false, .Show},
		{.Resume, A, .Granted, true, true, false, .Show},
		{.Resume, A, .Refused, true, true, false, .Refuse},
		{.Resume, {}, .Stop_Only, true, true, true, .Proceed},
		{.Resume, A, .Granted, true, true, true, .Proceed},
		{.Resume, A, .Refused, true, true, true, .Refuse},
		// Without a wait only the verdict decides.
		{.Resume, {}, .Refused, true, false, false, .Refuse},
		{.Resume, {}, .Stop_Only, true, false, true, .Proceed},
		{.Resume, A, .Push_Refused, true, false, false, .Refuse},
		{.Reconcile, A, .Granted, true, false, false, .Proceed},
		{.Reconcile, {}, .Refused, true, false, false, .Refuse},
		{.Reconcile, A, .Push_Refused, true, false, false, .Refuse},
	}
	for row, i in rows {
		got := resume_gate(row.op, row.given, row.verdict, row.launches, row.pending, row.safety)
		testing.expectf(t, got == row.want, "row %d: %v", i, got)
	}
}
