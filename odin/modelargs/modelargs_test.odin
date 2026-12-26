#+test
package modelargs

import "core:mem"
import "core:strings"
import "core:testing"
import mc "../modelconfig"

@(private = "file")
configured :: proc() -> mc.Config {
	c: mc.Config
	c.revision = 1
	for r in mc.Route {
		name := strings.concatenate({"fake-", mc.route_name(r)}, context.temp_allocator)
		c.routes[r].user = name
	}
	return c
}

// Space separated argv after the program name, against the expected result.
@(private = "file")
expect :: proc(t: ^testing.T, line, want: string, loc := #caller_location) {
	args := strings.fields(strings.concatenate({"noko ", line}, context.temp_allocator), context.temp_allocator)
	c := configured()
	p := plan(args)
	out, _, failure := fill(args, &p, &c, context.temp_allocator)
	testing.expect_value(t, failure, Fill_Failure.None, loc = loc)
	got := strings.join(out[1:], " ", context.temp_allocator)
	testing.expect_value(t, got, want, loc = loc)
}

@(private = "file")
unchanged :: proc(t: ^testing.T, line: string, loc := #caller_location) {
	expect(t, line, line, loc)
}

@(test)
each_table_row_inserts_after_the_selector :: proc(t: ^testing.T) {
	expect(t, "ai run --authorize-launch --claude /c --prompt-stdin", "ai run --authorize-launch --claude /c --model fake-claude-code --prompt-stdin")
	expect(t, "ai run --authorize-launch --codex /c", "ai run --authorize-launch --codex /c --model fake-codex")
	expect(t, "ai run --authorize-launch --cursor /c", "ai run --authorize-launch --cursor /c --model fake-cursor --grant-model fake-cursor")
	for p in ([]string{"pi-rpc", "cursor-acp", "kiro-acp", "opencode-acp", "muse-acp"}) {
		for verb in ([]string{"ai run", "workflow run", "run"}) {
			head := strings.concatenate({verb, " --authorize-launch --protocol ", p}, context.temp_allocator)
			want := strings.concatenate({head, " --model fake-", p, " --grant-model fake-", p, " f"}, context.temp_allocator)
			expect(t, strings.concatenate({head, " f"}, context.temp_allocator), want)
		}
	}
	for p in ([]string{"openai", "anthropic", "gemini", "openrouter", "cursor-api"}) {
		head := strings.concatenate({"ai run --authorize-launch --http ", p}, context.temp_allocator)
		expect(t, head, strings.concatenate({head, " --model fake-", p, " --grant-model fake-", p}, context.temp_allocator))
	}
	for verb in ([]string{"workflow run", "run", "package run", "package temp-run", "workflow package run", "workflow package temp-run"}) {
		head := strings.concatenate({verb, " --authorize-launch --claude /c"}, context.temp_allocator)
		expect(t, strings.concatenate({head, " f"}, context.temp_allocator), strings.concatenate({head, " --model fake-claude-code f"}, context.temp_allocator))
	}
	for p in ([]string{"openai", "anthropic", "gemini", "openrouter", "cursor-api"}) {
		head := strings.concatenate({"workflow run --authorize-launch --http ", p}, context.temp_allocator)
		expect(t, strings.concatenate({head, " f"}, context.temp_allocator), strings.concatenate({head, " --model fake-", p, " --grant-model fake-", p, " f"}, context.temp_allocator))
	}
	unchanged(t, "workflow run --authorize-launch --http openai --model mine f")
	unchanged(t, "workflow run --authorize-launch --http openai --grant-model mine f")
	expect(t, "workflow run --authorize-launch --antigravity /a f", "workflow run --authorize-launch --antigravity /a --model fake-antigravity f")
	expect(t, "run f --authorize-launch --codex /c", "run f --authorize-launch --codex /c --model fake-codex")
}

@(test)
explicit_values_are_unchanged :: proc(t: ^testing.T) {
	unchanged(t, "ai run --authorize-launch --claude /c --model mine")
	unchanged(t, "ai run --authorize-launch --codex /c --model=mine")
	unchanged(t, "ai run --authorize-launch --http openai --model mine --grant-model mine")
	unchanged(t, "workflow run --authorize-launch --protocol pi-rpc --model a/b --grant-model a/b f")
	unchanged(t, "workflow run --authorize-launch --profile claude /c /r --grant-model mine f")
}

@(test)
unclear_commands_insert_nothing :: proc(t: ^testing.T) {
	unchanged(t, "ai run --authorize-launch --cursor /c --model mine")
	unchanged(t, "ai run --authorize-launch --cursor /c --grant-model mine")
	unchanged(t, "ai run --authorize-launch --claude /c --codex /d")
	unchanged(t, "ai run --authorize-launch --claude /c --claude /d")
	unchanged(t, "ai run -- --authorize-launch --claude /c")
	unchanged(t, "ai run --claude /c -- --authorize-launch")
	unchanged(t, "ai run --claude /c")
	unchanged(t, "ai run --authorize-launch --claude")
	unchanged(t, "ai run --authorize-launch --protocol nope")
	unchanged(t, "ai run --authorize-launch --http nope")
	unchanged(t, "workflow run --authorize-launch --claude=/c f")
	unchanged(t, "workflow run --authorize-launch --claude /c --profile codex /d /r f")
	unchanged(t, "package run --authorize-launch --codex /c f")
	unchanged(t, "package install --authorize-launch --claude /c")
	unchanged(t, "doctor --authorize-launch --claude /c")
	// Only ai run reads the attached spelling.
	expect(t, "ai run --authorize-launch --claude=/c --usage", "ai run --authorize-launch --claude=/c --model fake-claude-code --usage")
}

@(test)
required_and_optional_without_a_model :: proc(t: ^testing.T) {
	empty: mc.Config
	Case :: struct {
		line:     string,
		required: bool,
		route:    mc.Route,
	}
	for c in ([]Case{
		{"noko ai run --authorize-launch --claude /c", false, .Claude_Code},
		{"noko ai run --authorize-launch --codex /c", false, .Codex},
		{"noko workflow run --authorize-launch --claude /c f", false, .Claude_Code},
		{"noko workflow run --authorize-launch --claude /c --prompt-limit 1 f", true, .Claude_Code},
		{"noko workflow run --authorize-launch --claude /c --retry-step-ceiling 1 f", true, .Claude_Code},
		{"noko workflow run --authorize-launch --codex /c f", true, .Codex},
		{"noko run f --authorize-launch --antigravity /c", true, .Antigravity},
		{"noko ai run --authorize-launch --cursor /c", true, .Cursor},
		{"noko ai run --authorize-launch --http gemini", true, .Gemini},
	}) {
		args := strings.fields(c.line, context.temp_allocator)
		p := plan(args)
		testing.expect_value(t, p.count, 1)
		out, missing, failure := fill(args, &p, &empty, context.temp_allocator)
		testing.expect_value(t, failure, Fill_Failure.Missing if c.required else Fill_Failure.None)
		if c.required {
			testing.expect_value(t, missing, c.route)
		} else {
			testing.expect_value(t, len(out), len(args))
		}
	}
	args := strings.fields("noko workflow run --authorize-launch --claude /c --store /s --run-id 1 f", context.temp_allocator)
	p := plan(args)
	testing.expect(t, p.count == 1 && p.needs[0].note)

	// A lost argv is not reported as a missing route, with a grant pair.
	c := configured()
	pair := strings.fields("noko ai run --authorize-launch --cursor /c", context.temp_allocator)
	cursor := plan(pair)
	refusals := 0
	starved := mem.Allocator{refuse_every, &refusals}
	out, _, failure := fill(pair, &cursor, &c, starved)
	testing.expect(t, refusals > 0 && out == nil)
	testing.expect_value(t, failure, Fill_Failure.Memory)
}

@(private = "file")
refuse_every :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	(^int)(data)^ += 1
	return nil, .Out_Of_Memory
}

@(test)
continuation_verbs_are_untouched :: proc(t: ^testing.T) {
	for verb in ([]string{"resume", "continue", "reconcile", "rerun"}) {
		line := strings.concatenate({"workflow ", verb, " --authorize-launch --claude /c --store /s"}, context.temp_allocator)
		unchanged(t, line)
		unchanged(t, strings.concatenate({"workflow ", verb, " --authorize-launch --profile codex /c /r"}, context.temp_allocator))
	}
}

@(test)
three_profiles_with_mixed_presence :: proc(t: ^testing.T) {
	expect(t,
		"workflow run --authorize-launch --default-profile claude --profile claude /c /r --profile codex /d /s --grant-model mine --profile agy /e /u f",
		"workflow run --authorize-launch --default-profile claude --profile claude /c /r --grant-model fake-claude-code --profile codex /d /s --grant-model mine --profile agy /e /u --grant-model fake-antigravity f")
	c: mc.Config
	c.routes[.Claude_Code].fetched = "fake-only"
	args := strings.fields("noko workflow run --authorize-launch --profile claude /c /r --profile pi-rpc /d /s f", context.temp_allocator)
	p := plan(args)
	_, missing, failure := fill(args, &p, &c, context.temp_allocator)
	testing.expect(t, failure == .Missing && missing == .Pi_Rpc)
}

@(test)
refused_names_the_route_or_stays_silent :: proc(t: ^testing.T) {
	Case :: struct {
		line:  string,
		bad:   bool,
		route: mc.Route,
	}
	// "~" stands for a byte no transport carries.
	for c in ([]Case{
		{"ai run --claude /c --model a~b", true, .Claude_Code},
		{"ai run --codex /c --model=a~b", true, .Codex},
		{"ai run --cursor /c --model a --grant-model a~b", true, .Cursor},
		{"ai run --protocol pi-rpc --model noslash", true, .Pi_Rpc},
		{"ai run --http gemini --model ..", true, .Gemini},
		{"ai run --http openai --model=-x", true, .OpenAI},
		{"ai run --claude /c --allow-model a~b", true, .Claude_Code},
		{"workflow run --antigravity /a --grant-model a~b f", true, .Antigravity},
		{"run f --codex /c --model a~b", true, .Codex},
		{"package run --claude /c --model a~b f", true, .Claude_Code},
		{"package temp-run --claude /c --model a~b f", true, .Claude_Code},
		{"workflow package run --claude /c --model a~b f", true, .Claude_Code},
		{"workflow resume --claude /c --model a~b", true, .Claude_Code},
		{"workflow continue --protocol muse-acp --grant-model a~b", true, .Muse_Acp},
		{"workflow run --profile claude /c /r --grant-model ok --profile codex /d /s --grant-model a~b f", true, .Codex},
		{"workflow resume --profile agy /c /r --grant-model a~b", true, .Antigravity},
		// Silent: the parser owns the report.
		{"ai run --claude /c --model a/b@1[1m]", false, .Claude_Code},
		{"ai run --claude /c --model -x", false, .Claude_Code},
		{"ai run --claude /c --model", false, .Claude_Code},
		{"ai run --claude /c --model= a~b", false, .Claude_Code},
		{"ai run --model a~b", false, .Claude_Code},
		{"ai run --claude /c --codex /d --model a~b", false, .Claude_Code},
		{"ai run --protocol nope --model a~b", false, .Claude_Code},
		{"ai run --claude /c -- --model a~b", false, .Claude_Code},
		{"workflow run --claude /c --model --x f", false, .Claude_Code},
		{"workflow run --claude /c --profile codex /d /r --grant-model a~b f", false, .Claude_Code},
		{"workflow run --profile nope /c /r --grant-model a~b f", false, .Claude_Code},
		{"package install --claude /c --model a~b", false, .Claude_Code},
		{"doctor --model a~b", false, .Claude_Code},
	}) {
		args := strings.fields(strings.concatenate({"noko ", c.line}, context.temp_allocator), context.temp_allocator)
		for &a in args {
			a, _ = strings.replace_all(a, "~", " ", context.temp_allocator)
		}
		route, bad := refused(args)
		testing.expectf(t, bad == c.bad && (!bad || route == c.route), "%q: %v %v", c.line, route, bad)
	}
	over := strings.concatenate({"v/", strings.repeat("m", 255, context.temp_allocator)}, context.temp_allocator)
	_, ok_bad := refused({"noko", "ai", "run", "--claude", "/c", "--model", over[:256]})
	_, over_bad := refused({"noko", "ai", "run", "--claude", "/c", "--model", over})
	testing.expect(t, !ok_bad && over_bad)
}
