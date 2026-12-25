#+test
package aicli

// Argv decisions, refusal rows and the usage line of the five local protocol
// routes. Nothing here reads stdin, the filesystem or starts a process.

import "core:testing"
import "../adapter"
import "../agentusage"
import "../cliargs"
import agent "../../vendor/miko/agent"

@(private = "file")
decide_args :: proc(args: []string) -> Decision {
	items: [RUN_ITEMS]cliargs.Item
	return decide(args, items[:])
}

@(private = "file")
PROFILE_NAMES := [5]string{"pi-rpc", "cursor-acp", "kiro-acp", "opencode-acp", "muse-acp"}

@(private = "file")
model_for :: proc(profile: string) -> string {
	return "openai/gpt-4o" if profile == "pi-rpc" else "gpt-4o"
}

// The reviewed argv of one local protocol run, ending in a literal prompt.
@(private = "file")
base_args :: proc(profile: string, buf: ^[19]string) -> []string {
	m := model_for(profile)
	buf^ = {
		"ai", "run", "--authorize-launch", "--protocol", profile, "--grant-launcher", profile,
		"--executable", "/x/launcher", "--workdir", "/x/work", "--scratch-root", "/x/scratch",
		"--model", m, "--grant-model", m, "--", "prompt ü --help",
	}
	return buf[:19]
}

// Replaces the value of `flag`, or removes the pair when `value` is "-drop-".
@(private = "file")
edited :: proc(args: []string, flag, value: string, out: ^[22]string) -> []string {
	n := 0
	i := 0
	for i < len(args) {
		if args[i] == flag && i + 1 < len(args) {
			if value != "-drop-" {
				out[n] = flag
				out[n + 1] = value
				n += 2
			}
			i += 2
			continue
		}
		out[n] = args[i]
		n += 1
		i += 1
	}
	return out[:n]
}

@(test)
test_protocol_decisions_accept_each_profile :: proc(t: ^testing.T) {
	routes := [5]adapter.Route{.Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp}
	for profile, i in PROFILE_NAMES {
		buf: [19]string
		d := decide_args(base_args(profile, &buf))
		testing.expectf(t, d.kind == .Run, "%s: %v %v", profile, d.kind, d.stop)
		testing.expect_value(t, d.request.route, routes[i])
		testing.expect_value(t, d.request.consent, Consent.Granted)
		testing.expect_value(t, d.request.effort, agent.Effort.Unset)
		testing.expect(t, !d.request.trusted_profile && d.request.home == "")
		testing.expect_value(t, d.request.executable, "/x/launcher")
		testing.expect_value(t, d.request.working_dir, "/x/work")
		testing.expect_value(t, d.request.scratch_root, "/x/scratch")
		testing.expect_value(t, d.request.model, model_for(profile))
		testing.expect_value(t, d.request.grant_model, model_for(profile))
		testing.expect_value(t, d.request.prompt, "prompt ü --help")
		testing.expect_value(t, d.request.source, Prompt_Source.Literal)
		testing.expect_value(t, d.request.deadline_ms, u64(DEFAULT_DEADLINE_MS))
	}
}

@(test)
test_protocol_decisions_refuse_before_any_effect :: proc(t: ^testing.T) {
	Row :: struct {
		flag, value: string,
		want:        Stop,
	}
	rows := []Row {
		{"--protocol", "pi", .Protocol_Unknown},
		{"--protocol", "", .Protocol_Unknown},
		{"--protocol", "Pi-Rpc", .Protocol_Unknown},
		{"--protocol", "antigravity", .Protocol_Unknown},
		{"--grant-launcher", "muse-acp", .Protocol_Grant_Invalid},
		{"--grant-launcher", "", .Protocol_Grant_Invalid},
		{"--grant-launcher", "-drop-", .Protocol_Grant_Invalid},
		{"--executable", "-drop-", .Protocol_Grant_Invalid},
		{"--scratch-root", "-drop-", .Protocol_Grant_Invalid},
		{"--workdir", "-drop-", .Workdir_Required},
		{"--executable", "launcher", .Protocol_Path_Invalid},
		{"--executable", "", .Protocol_Path_Invalid},
		{"--executable", "/x/work/launcher", .Protocol_Path_Invalid},
		{"--executable", "/x/scratch/launcher", .Protocol_Path_Invalid},
		{"--workdir", "work", .Protocol_Path_Invalid},
		{"--workdir", "/x/../work", .Protocol_Path_Invalid},
		{"--scratch-root", "/x/work/inner", .Protocol_Path_Invalid},
		{"--scratch-root", "/x/work", .Protocol_Path_Invalid},
		{"--model", "-drop-", .Protocol_Model_Invalid},
		{"--grant-model", "-drop-", .Protocol_Model_Invalid},
		{"--model", "other", .Protocol_Model_Invalid},
		{"--model", "", .Protocol_Model_Invalid},
		{"--model", "pi", .Protocol_Model_Invalid},
		{"--deadline-ms", "0", .Deadline_Invalid},
		{"--deadline-ms", "86399001", .Deadline_Invalid},
		{"--claude", "/x/claude", .Protocol_Conflict},
		{"--codex", "/x/codex", .Protocol_Conflict},
		{"--home", "/x/home", .Protocol_Option_Invalid},
		{"--effort", "none", .Protocol_Option_Invalid},
		{"--effort", "medium", .Protocol_Option_Invalid},
		{"--effort", "bogus", .Protocol_Option_Invalid},
		{"--plugin", "x", .Syntax},
		{"--session", "x", .Syntax},
		{"--protocol", "-drop-", .Protocol_Grant_Invalid},
	}
	for base_row in rows {
		for profile in PROFILE_NAMES {
			row := base_row
			// A grant naming the selected profile is the correct grant, so the
			// mismatched-grant row uses a different valid profile name there.
			if row.flag == "--grant-launcher" && row.value == profile {
				row.value = profile == "cursor-acp" ? "kiro-acp" : "cursor-acp"
			}
			buf: [19]string
			out: [22]string
			args: []string
			if row.flag == "--deadline-ms" || row.flag == "--claude" || row.flag == "--codex" || row.flag == "--home" ||
			   row.flag == "--effort" || row.flag == "--plugin" || row.flag == "--session" {
				// Options absent from the base argv are appended before the prompt.
				base := base_args(profile, &buf)
				n := len(base) - 2
				for k in 0 ..< n {
					out[k] = base[k]
				}
				out[n] = row.flag
				out[n + 1] = row.value
				out[n + 2] = "--"
				out[n + 3] = base[len(base) - 1]
				args = out[:n + 4]
			} else if row.flag == "--protocol" && row.value == "-drop-" {
				args = edited(base_args(profile, &buf), "--protocol", "-drop-", &out)
			} else {
				args = edited(base_args(profile, &buf), row.flag, row.value, &out)
			}
			d := decide_args(args)
			testing.expectf(t, d.kind == .Usage && d.stop == row.want, "%s %s %q: %v %v, wanted %v", profile, row.flag, row.value, d.kind, d.stop, row.want)
			testing.expect_value(t, exit_code(d.stop), 2)
		}
	}
	// A grant option without --protocol is a mixed route, never ignored.
	for flag in ([4]string{"--grant-launcher", "--executable", "--scratch-root", "--grant-model"}) {
		args := []string{"ai", "run", "--authorize-launch", "--claude", "/x/claude", "--workdir", "/x/work", "--home", "/x/home", flag, "v", "--", "p"}
		d := decide_args(args)
		testing.expectf(t, d.kind == .Usage && d.stop == .Protocol_Grant_Invalid, "%s: %v %v", flag, d.kind, d.stop)
	}
	// Consent is still the first requirement.
	unconsented := []string{"ai", "run", "--protocol", "pi-rpc", "--grant-launcher", "pi-rpc", "--executable", "/x/launcher",
		"--workdir", "/x/work", "--scratch-root", "/x/scratch", "--model", "openai/gpt-4o", "--grant-model", "openai/gpt-4o", "--", "p"}
	testing.expect_value(t, decide_args(unconsented).stop, Stop.Consent_Required)
	// Duplicates, prompts and arity keep their older rows.
	args := []string{"ai", "run", "--authorize-launch", "--protocol", "pi-rpc", "--protocol", "pi-rpc"}
	testing.expect_value(t, decide_args(args).stop, Stop.Syntax)
	extra := [?]string{"ai", "run", "--prompt-stdin", "--authorize-launch", "--protocol", "pi-rpc", "--grant-launcher", "pi-rpc",
		"--executable", "/x/launcher", "--workdir", "/x/work", "--scratch-root", "/x/scratch", "--model", "openai/gpt-4o",
		"--grant-model", "openai/gpt-4o", "--", "p"}
	testing.expect_value(t, decide_args(extra[:]).stop, Stop.Prompt_Conflict)
}

@(test)
test_existing_routes_decide_as_before :: proc(t: ^testing.T) {
	claude := []string{"ai", "run", "--authorize-launch", "--claude", "/x/claude", "--workdir", "/x/work", "--home", "/x/home", "--", "p"}
	d := decide_args(claude)
	testing.expect(t, d.kind == .Run && d.request.route == .Claude_Code && d.request.scratch_root == "" && d.request.grant_model == "")
	codex := []string{"ai", "run", "--authorize-launch", "--codex", "/x/codex", "--workdir", "/x/work", "--home", "/x/work/h",
		"--model", "gpt-5", "--trusted-profile", "--", "p"}
	d = decide_args(codex)
	testing.expect(t, d.kind == .Run && d.request.route == .Codex && d.request.effort == .Medium && d.request.trusted_profile)
	testing.expect_value(t, decide_args([]string{"ai", "run", "--authorize-launch", "--workdir", "/x", "--home", "/h", "--", "p"}).stop, Stop.Executable_Required)
	testing.expect_value(t, decide_args([]string{"ai", "run", "--claude", "/x/claude", "--workdir", "/x", "--home", "/h", "--", "p"}).stop, Stop.Consent_Required)
}

@(test)
test_protocol_host_invalid_is_a_pre_launch_usage_class_stop :: proc(t: ^testing.T) {
	m := machine_init()
	testing.expect(t, !machine_host_invalid(&m)) // not before a decision
	testing.expect_value(t, m.faults, u8(1))
	buf: [19]string
	d := decide_args(base_args("pi-rpc", &buf))
	testing.expect(t, machine_decide(&m, d))
	testing.expect_value(t, m.phase, Phase.Ready)
	testing.expect(t, machine_host_invalid(&m))
	testing.expect_value(t, m.phase, Phase.Report)
	testing.expect_value(t, m.stop, Stop.Protocol_Host_Invalid)
	testing.expect_value(t, m.launches, u8(0))
	testing.expect_value(t, m.stdin_reads, u8(0))
	testing.expect_value(t, exit_code(m.stop), 2)
	testing.expect(t, !machine_host_invalid(&m)) // and never twice
	for s in ([]Stop{.Protocol_Unknown, .Protocol_Conflict, .Protocol_Option_Invalid, .Protocol_Grant_Invalid, .Protocol_Model_Invalid, .Protocol_Path_Invalid, .Protocol_Host_Invalid}) {
		testing.expect_value(t, exit_code(s), 2)
		testing.expect(t, len(stop_message(s)) > 0 && stop_message(s) != "internal error")
	}
	testing.expect(t, argv_stop(.Protocol_Path_Invalid) && !argv_stop(.Protocol_Host_Invalid))
}

@(test)
test_protocol_usage_line_keeps_unknown_apart_from_zero :: proc(t: ^testing.T) {
	buf: [512]u8
	usage := agent.Usage{present = {.Input, .Output}, input_tokens = 7, output_tokens = 0}
	sample, status := agentusage.canonical_sample(usage)
	testing.expect_value(t, status, agentusage.Status.Applied)
	line := render_protocol_usage(buf[:], .Cursor_Acp, sample)
	testing.expect_value(t, line, "noko: cursor-acp usage serial=1 input=7 output=0 cached=? total=? reasoning=? window=? cost_usd=?")
	full := agent.Usage{
		present = {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Context_Window, .Cost_USD},
		input_tokens = 1, output_tokens = 2, cached_input_tokens = 3, total_tokens = 4, reasoning_output_tokens = 5,
		context_window = 6, cost_usd = 0.25,
	}
	sample, status = agentusage.canonical_sample(full)
	testing.expect_value(t, status, agentusage.Status.Applied)
	line = render_protocol_usage(buf[:], .Pi_Rpc, sample)
	testing.expect_value(t, line, "noko: pi-rpc usage serial=1 input=1 output=2 cached=3 total=4 reasoning=5 window=6 cost_usd=0.250000000")
	empty, _ := agentusage.canonical_sample(agent.Usage{})
	testing.expect_value(t, render_protocol_usage(buf[:], .Muse_Acp, empty), "noko: muse-acp usage serial=1 input=? output=? cached=? total=? reasoning=? window=? cost_usd=?")
	testing.expect_value(t, render_protocol_usage(buf[:], .Claude_Code, empty), "")
	testing.expect_value(t, render_protocol_usage(buf[:20], .Pi_Rpc, empty), "")
	_, bad := agentusage.canonical_sample(agent.Usage{present = {.Cost_USD}, cost_usd = -1})
	testing.expect(t, bad != agentusage.Status.Applied)
}

@(test)
test_protocol_help_names_every_new_option :: proc(t: ^testing.T) {
	for opt in ([]string{"--protocol", "--grant-launcher", "--executable", "--scratch-root", "--grant-model", "pi-rpc", "cursor-acp", "kiro-acp", "opencode-acp", "muse-acp"}) {
		testing.expectf(t, contains(HELP_TEXT, opt), "help lacks %s", opt)
	}
}
