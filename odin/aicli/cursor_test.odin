#+test
package aicli

// Argv decisions, refusal rows and the usage line of the standalone Cursor route.
// Nothing here reads stdin, the filesystem or starts a process.

import "core:testing"
import "../adapter"
import "../agentusage"
import "../cliargs"
import agent "../../vendor/miko/agent"

@(private = "file")
cursor_decide :: proc(args: []string) -> Decision {
	items: [RUN_ITEMS]cliargs.Item
	return decide(args, items[:])
}

@(private = "file")
CURSOR_ARGS :: [?]string {
	"ai", "run", "--authorize-launch", "--cursor", "/x/launcher", "--trusted-profile", "--workdir", "/x/work",
	"--home", "/x/home", "--tmp-dir", "/x/tmp", "--model", "composer-1.5", "--grant-model", "composer-1.5",
	"--", "prompt ü --help",
}

@(test)
cursor_run_decision :: proc(t: ^testing.T) {
	args := CURSOR_ARGS
	d := cursor_decide(args[:])
	testing.expect_value(t, d.kind, Decision_Kind.Run)
	r := d.request
	testing.expect_value(t, r.route, adapter.Route.Cursor)
	testing.expect_value(t, r.consent, Consent.Granted)
	testing.expect(t, r.trusted_profile)
	testing.expect_value(t, r.executable, "/x/launcher")
	testing.expect_value(t, r.working_dir, "/x/work")
	testing.expect_value(t, r.home, "/x/home")
	testing.expect_value(t, r.tmp_dir, "/x/tmp")
	testing.expect_value(t, r.model, "composer-1.5")
	testing.expect_value(t, r.prompt, "prompt ü --help")
	testing.expect_value(t, r.deadline_ms, u64(DEFAULT_DEADLINE_MS))
	testing.expect_value(t, r.effort, agent.Effort.Unset)
}

@(private = "file")
refuse_with :: proc(t: ^testing.T, args: []string, want: Stop, loc := #caller_location) {
	d := cursor_decide(args)
	testing.expect_value(t, d.kind, Decision_Kind.Usage, loc)
	testing.expect_value(t, d.stop, want, loc)
	testing.expect_value(t, exit_code(d.stop), 2, loc)
}

@(test)
cursor_refusal_rows :: proc(t: ^testing.T) {
	base := CURSOR_ARGS
	// Missing pieces.
	refuse_with(t, []string{"ai", "run", "--cursor", "/x/launcher", "--trusted-profile"}, .Consent_Required)
	{
		a := [?]string{"ai", "run", "--authorize-launch", "--cursor", "/x/launcher", "--workdir", "/x/work", "--home", "/x/home", "--tmp-dir", "/x/tmp", "--model", "m", "--grant-model", "m", "--", "p"}
		refuse_with(t, a[:], .Cursor_Trust_Required)
	}
	{
		a := [?]string{"ai", "run", "--authorize-launch", "--cursor", "/x/launcher", "--trusted-profile", "--workdir", "/x/work", "--home", "/x/home", "--model", "m", "--grant-model", "m", "--", "p"}
		refuse_with(t, a[:], .Cursor_Path_Invalid)
	}
	{
		a := [?]string{"ai", "run", "--authorize-launch", "--cursor", "/x/launcher", "--trusted-profile", "--workdir", "/x/work", "--home", "/x/home", "--tmp-dir", "/x/tmp", "--model", "m", "--", "p"}
		refuse_with(t, a[:], .Cursor_Model_Invalid)
	}
	{
		a := [?]string{"ai", "run", "--authorize-launch", "--cursor", "/x/launcher", "--trusted-profile", "--workdir", "/x/work", "--home", "/x/home", "--tmp-dir", "/x/tmp", "--model", "m", "--grant-model", "n", "--", "p"}
		refuse_with(t, a[:], .Cursor_Model_Invalid)
	}
	for bad in ([?]string{"a b", "a\tb", "a\x7f", "é", ""}) {
		a := [?]string{"ai", "run", "--authorize-launch", "--cursor", "/x/launcher", "--trusted-profile", "--workdir", "/x/work", "--home", "/x/home", "--tmp-dir", "/x/tmp", "--model", bad, "--grant-model", bad, "--", "p"}
		refuse_with(t, a[:], .Cursor_Model_Invalid)
	}
	{
		// A separate flag-like value is a syntax error. The attached form reaches the model rule.
		a := [?]string{"ai", "run", "--authorize-launch", "--cursor", "/x/launcher", "--trusted-profile", "--workdir", "/x/work", "--home", "/x/home", "--tmp-dir", "/x/tmp", "--model=-a", "--grant-model=-a", "--", "p"}
		refuse_with(t, a[:], .Cursor_Model_Invalid)
		sep := [?]string{"ai", "run", "--authorize-launch", "--cursor", "/x/launcher", "--trusted-profile", "--workdir", "/x/work", "--home", "/x/home", "--tmp-dir", "/x/tmp", "--model", "-a", "--grant-model", "-a", "--", "p"}
		refuse_with(t, sep[:], .Syntax)
	}
	// Mixed selectors, in either order, and strays.
	mixed := [?]string{"ai", "run", "--authorize-launch", "--cursor", "/x/launcher", "--protocol", "cursor-acp", "--grant-launcher", "cursor-acp", "--executable", "/x/launcher", "--workdir", "/x/work", "--scratch-root", "/x/scratch", "--model", "m", "--grant-model", "m", "--", "p"}
	refuse_with(t, mixed[:], .Cursor_Conflict)
	reversed := [?]string{"ai", "run", "--authorize-launch", "--protocol", "cursor-acp", "--grant-launcher", "cursor-acp", "--executable", "/x/launcher", "--workdir", "/x/work", "--scratch-root", "/x/scratch", "--model", "m", "--grant-model", "m", "--cursor", "/x/launcher", "--", "p"}
	refuse_with(t, reversed[:], .Cursor_Conflict)
	for extra in ([?]string{"--claude", "--codex"}) {
		a := [?]string{"ai", "run", "--authorize-launch", "--cursor", "/x/launcher", extra, "/x/other", "--trusted-profile", "--workdir", "/x/work", "--home", "/x/home", "--tmp-dir", "/x/tmp", "--model", "m", "--grant-model", "m", "--", "p"}
		refuse_with(t, a[:], .Cursor_Conflict)
	}
	for extra in ([?]string{"--grant-launcher", "--executable", "--scratch-root"}) {
		a := [?]string{"ai", "run", "--authorize-launch", "--cursor", "/x/launcher", extra, "x", "--trusted-profile", "--workdir", "/x/work", "--home", "/x/home", "--tmp-dir", "/x/tmp", "--model", "m", "--grant-model", "m", "--", "p"}
		refuse_with(t, a[:], .Cursor_Option_Invalid)
	}
	{
		a := [?]string{"ai", "run", "--authorize-launch", "--cursor", "/x/launcher", "--effort", "low", "--trusted-profile", "--workdir", "/x/work", "--home", "/x/home", "--tmp-dir", "/x/tmp", "--model", "m", "--grant-model", "m", "--", "p"}
		refuse_with(t, a[:], .Cursor_Option_Invalid)
		stray := [?]string{"ai", "run", "--authorize-launch", "--claude", "/x/launcher", "--tmp-dir", "/x/tmp", "--workdir", "/x/work", "--home", "/x/home", "--", "p"}
		refuse_with(t, stray[:], .Cursor_Option_Invalid)
	}
	// Paths: relative, nested, equal, launcher inside a directory.
	for pair in ([?][2]string{{"--workdir", "work"}, {"--home", "home"}, {"--tmp-dir", "tmp"}}) {
		a := base
		for i in 0 ..< len(a) - 1 {
			if a[i] == pair[0] { a[i + 1] = pair[1] }
		}
		want := Stop.Cursor_Path_Invalid
		if pair[0] == "--workdir" { want = .Workdir_Not_Absolute }
		if pair[0] == "--home" { want = .Home_Not_Absolute }
		refuse_with(t, a[:], want)
	}
	for pair in ([?][2]string{{"--home", "/x/work/home"}, {"--tmp-dir", "/x/home"}, {"--tmp-dir", "/x/work"}, {"--cursor", "/x/work/launcher"}}) {
		a := base
		for i in 0 ..< len(a) - 1 {
			if a[i] == pair[0] { a[i + 1] = pair[1] }
		}
		refuse_with(t, a[:], .Cursor_Path_Invalid)
	}
}

@(test)
cursor_routes_stay_apart :: proc(t: ^testing.T) {
	// The ACP profile keeps its value and its route; Cursor is appended after Muse.
	testing.expect_value(t, int(adapter.Route.Cursor_Acp), 5)
	testing.expect_value(t, int(adapter.Route.Muse_Acp), 8)
	testing.expect_value(t, int(adapter.Route.Cursor), 9)
	acp := [?]string{"ai", "run", "--authorize-launch", "--protocol", "cursor-acp", "--grant-launcher", "cursor-acp", "--executable", "/x/launcher", "--workdir", "/x/work", "--scratch-root", "/x/scratch", "--model", "gpt-4o", "--grant-model", "gpt-4o", "--", "p"}
	d := cursor_decide(acp[:])
	testing.expect_value(t, d.kind, Decision_Kind.Run)
	testing.expect_value(t, d.request.route, adapter.Route.Cursor_Acp)
	for bad in ([?]string{"cursor", "Cursor-acp", "cursor-cli"}) {
		a := acp
		a[4] = bad
		a[6] = bad
		testing.expect_value(t, cursor_decide(a[:]).stop, Stop.Protocol_Unknown)
	}
}

@(test)
cursor_usage_line :: proc(t: ^testing.T) {
	buf: [512]u8
	empty, _ := agentusage.canonical_sample(agent.Usage{})
	testing.expect_value(
		t, render_cursor_usage(buf[:], empty),
		"noko: cursor usage input=? output=? cached=? total=? reasoning=? context_used=? window=? cost_usd=?",
	)
	zero, _ := agentusage.canonical_sample(agent.Usage{present = {.Input, .Output}})
	testing.expect_value(
		t, render_cursor_usage(buf[:], zero),
		"noko: cursor usage input=0 output=0 cached=? total=? reasoning=? context_used=? window=? cost_usd=?",
	)
	full, status := agentusage.canonical_sample(agent.Usage{
		present = {.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Context_Used, .Context_Window, .Cost_USD},
		input_tokens = 3, output_tokens = 2, cached_input_tokens = 1, total_tokens = 5, reasoning_output_tokens = 0,
		context_used = 9, context_window = 200000, cost_usd = 0.5,
	})
	testing.expect_value(t, status, agentusage.Status.Applied)
	testing.expect_value(
		t, render_cursor_usage(buf[:], full),
		"noko: cursor usage input=3 output=2 cached=1 total=5 reasoning=0 context_used=9 window=200000 cost_usd=0.500000000",
	)
	small: [8]u8
	testing.expect_value(t, render_cursor_usage(small[:], full), "")
}

@(test)
cursor_stops_are_usage_rows :: proc(t: ^testing.T) {
	for s in ([?]Stop{.Cursor_Conflict, .Cursor_Option_Invalid, .Cursor_Trust_Required, .Cursor_Model_Invalid, .Cursor_Path_Invalid}) {
		testing.expect(t, usage_stop(s) && argv_stop(s))
		testing.expect_value(t, exit_code(s), 2)
		testing.expect(t, len(stop_message(s)) > 0 && stop_message(s) != "internal error")
	}
}
