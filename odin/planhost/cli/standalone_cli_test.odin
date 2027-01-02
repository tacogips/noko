#+test
package cli

import "core:strings"
import "core:testing"
import fr "../../flowrun"

TWO_AGENTS :: `{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"hi"},{"id":"a","kind":"agent"},{"id":"b","kind":"agent"}],"steps":[{"id":"s","nodeId":"seed"},{"id":"x","nodeId":"a"},{"id":"y","nodeId":"b"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"x"}},{"fromStepId":"x","target":{"kind":"local","toStepId":"y"}}]}`

Checks :: struct {
	using fake: Fake,
	calls:      int,
	allow:      bool,
}

@(private)
allow_grant :: proc(ctx: rawptr, g: ^fr.Grant) -> bool {
	c := (^Checks)(ctx)
	c.calls += 1
	return c.allow && g != nil && g.standalone.active
}

@(private)
run_checked :: proc(c: ^Checks, tail: []string, with_check: bool) -> int {
	strings.builder_init(&c.out, context.temp_allocator)
	strings.builder_init(&c.err, context.temp_allocator)
	h := Host{ctx = c, snapshot_plain = fake_snap, snapshot_strict = fake_snap, write = fake_write,
		arm = fake_arm, disarm = fake_disarm, driver = fake_driver}
	if with_check { h.check_grant = allow_grant }
	return execute_run(h, tail, context.allocator)
}

@(private)
agy_args :: proc(node: string, file: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	append(&out, "--authorize-launch", "--antigravity", "/x/agy", "--workdir", "/w", "--scratch-root", "/s",
		"--model", "fixture-route-b")
	append(&out, "--node", node, file)
	return out[:]
}

@(test)
test_standalone_bound_node_runs_once :: proc(t: ^testing.T) {
	c := Checks{fake = Fake{data = transmute([]u8)string(AGENT)}, allow = true}
	testing.expect_value(t, run_checked(&c, agy_args("a", "f"), true), 0)
	testing.expect_value(t, c.starts, 1)
	testing.expect_value(t, c.joins, 1)
	testing.expect_value(t, c.calls, 1)
	testing.expect_value(t, strings.to_string(c.out), "green\n")
}

@(test)
test_standalone_wrong_or_later_node_is_denied_with_zero_effects :: proc(t: ^testing.T) {
	Case :: struct {
		plan, node: string,
	}
	for plan in ([]Case{{AGENT, "z"}, {TWO_AGENTS, "a"}, {TWO_AGENTS, "b"}}) {
		c := Checks{fake = Fake{data = transmute([]u8)string(plan.plan)}, allow = true}
		testing.expect_value(t, run_checked(&c, agy_args(plan.node, "f"), true), 1)
		testing.expect_value(t, strings.to_string(c.err), "noko: workflow run: denied\n")
		testing.expect_value(t, strings.to_string(c.out), "")
		testing.expect_value(t, c.arms, 0)
		testing.expect_value(t, c.starts, 0)
		testing.expect_value(t, c.calls, 0) // binding is decided before any path check
	}
}

@(test)
test_standalone_failed_or_missing_path_check_is_denied :: proc(t: ^testing.T) {
	c := Checks{fake = Fake{data = transmute([]u8)string(AGENT)}, allow = false}
	testing.expect_value(t, run_checked(&c, agy_args("a", "f"), true), 1)
	testing.expect_value(t, strings.to_string(c.err), "noko: workflow run: denied\n")
	testing.expect_value(t, c.arms, 0)
	testing.expect_value(t, c.starts, 0)
	testing.expect_value(t, c.calls, 1)

	c2 := Checks{fake = Fake{data = transmute([]u8)string(AGENT)}, allow = true}
	testing.expect_value(t, run_checked(&c2, agy_args("a", "f"), false), 1)
	testing.expect_value(t, c2.arms, 0)
	testing.expect_value(t, c2.starts, 0)
}

@(test)
test_usage_flag_fits_the_longest_complete_standalone_grants :: proc(t: ^testing.T) {
	buf: [MAX_STANDALONE_USAGE_TAIL]string
	// The protocol row, both numeric options and the flag make exactly 23 tokens.
	protocol := []string{"--authorize-launch", "--protocol", "pi-rpc", "--grant-launcher", "pi-rpc", "--executable", "/x/p",
		"--scratch-root", "/s", "--grant-model", "m", "--workdir", "/w", "--model", "m", "--node", "a",
		"--max-steps", "9", "--deadline-ms", "60000", "--usage", "f"}
	testing.expect_value(t, len(protocol), MAX_STANDALONE_USAGE_TAIL)
	got, used, ok := strip_usage(protocol, buf[:])
	testing.expect(t, ok && used && len(got) == len(protocol) - 1)
	for i in 0 ..< len(got) {
		want := protocol[i] if i < 21 else protocol[i + 1]
		testing.expect_value(t, got[i], want)
	}

	// The Codex row and the Antigravity row are shorter and also fit.
	codex := []string{"--usage", "--authorize-launch", "--codex", "/x/c", "--trusted-profile", "--home", "/h",
		"--workdir", "/w", "--model", "m", "--node", "a", "--max-steps", "9", "--deadline-ms", "60000", "f"}
	_, cused, cok := strip_usage(codex, buf[:])
	testing.expect(t, cok && cused)
	agy := agy_args("a", "f")
	lead := make([]string, len(agy) + 1, context.temp_allocator)
	copy(lead[1:], agy)
	lead[0] = USAGE_FLAG
	_, aused, aok := strip_usage(lead, buf[:])
	testing.expect(t, aok && aused)

	// One token more than the standalone bound is refused before any copy.
	over: [MAX_STANDALONE_USAGE_TAIL + 1]string
	copy(over[:], protocol)
	over[len(protocol)] = "g"
	_, oused, ook := strip_usage(over[:], buf[:])
	testing.expect(t, !ook && !oused)

	// Without a standalone selector the legacy bound still applies.
	legacy: [MAX_USAGE_TAIL + 1]string
	for &s in legacy { s = "--authorize-launch" }
	legacy[2] = USAGE_FLAG
	_, lused, lok := strip_usage(legacy[:], buf[:])
	testing.expect(t, !lok && !lused)

	// A short caller buffer is refused for a standalone tail.
	short: [MAX_USAGE_TAIL]string
	_, sused, sok := strip_usage(protocol, short[:])
	testing.expect(t, !sok && !sused)

	// The flag in the value position of any standalone option is never removed.
	for name in ([]string{"--codex", "--antigravity", "--protocol", "--grant-launcher", "--executable",
		"--scratch-root", "--node", "--grant-model", "--model", "--workdir", "--home"}) {
		tail := []string{"--authorize-launch", name, USAGE_FLAG, "x", "f"}
		_, vused, vok := strip_usage(tail, buf[:])
		testing.expect(t, !vok && !vused)
	}
}

@(test)
test_standalone_usage_precedes_snapshot_and_strict_form_rejects_selectors :: proc(t: ^testing.T) {
	c := Checks{fake = Fake{data = transmute([]u8)string(AGENT)}, allow = true}
	// Missing node: usage, exit 2, the file is never read.
	args := []string{"--authorize-launch", "--antigravity", "/x/agy", "--workdir", "/w", "--scratch-root", "/s", "--model", "fixture-route-b", "f"}
	testing.expect_value(t, run_checked(&c, args, true), 2)
	testing.expect_value(t, c.snaps, 0)
	// The strict --file form keeps the Claude-only parser.
	c2 := Checks{fake = Fake{data = transmute([]u8)string(AGENT)}, allow = true}
	strict := []string{"--file", "f", "--authorize-launch", "--antigravity", "/x/agy", "--workdir", "/w", "--scratch-root", "/s", "--node", "a", "--model", "fixture-route-b"}
	testing.expect_value(t, run_checked(&c2, strict, true), 2)
	testing.expect_value(t, c2.snaps, 0)
	testing.expect_value(t, c2.starts, 0)
	// An agent plan without any grant is still denied.
	c3 := Checks{fake = Fake{data = transmute([]u8)string(AGENT)}, allow = true}
	testing.expect_value(t, run_checked(&c3, []string{"f"}, true), 1)
	testing.expect_value(t, strings.to_string(c3.err), "noko: workflow run: denied\n")
	testing.expect_value(t, c3.starts, 0)
}
