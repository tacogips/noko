#+test
package meshagent

import delegate "../delegate"
import "core:testing"

@(private = "file")
BASE := [?]string{"--authorize-launch", "--agent", "claude-code", "--executable", "/opt/bin/claude", "--home", "/h"}

@(private = "file")
with :: proc(extra: ..string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	append(&out, ..BASE[:])
	append(&out, ..extra)
	return out[:]
}

@(test)
serve_options_reuse_the_send_rules :: proc(t: ^testing.T) {
	req, problem := parse(with())
	testing.expect_value(t, problem, "")
	testing.expect_value(t, req.max_drones, 1)
	testing.expect_value(t, req.launch.text, "")
	testing.expect_value(t, req.launch.executable, "/opt/bin/claude")
	testing.expect_value(t, req.launch.agent, delegate.Agent.Claude_Code)
	testing.expect(t, req.launch.access.level == .Danger_Full_Access)
	testing.expect_value(t, req.launch.deadline_ms, delegate.DEFAULT_DEADLINE_MS)

	for n in ([]string{"1", "4"}) {
		got, why := parse(with("--max-drones", n))
		testing.expect_value(t, why, "")
		testing.expect_value(t, got.max_drones, n == "1" ? 1 : 4)
	}
	for n in ([]string{"0", "5", "10", "x"}) {
		_, why := parse(with("--max-drones", n))
		testing.expectf(t, why == "--max-drones must be 1 to 4", "%q gave %q", n, why)
	}
	for extra in ([][]string{{"--topic", "ops"}, {"--detach"}, {"--local"}, {"--output", "json"}, {"--node", "n"}, {"--max-drones", "1", "--max-drones", "2"}, {"--model"}, {"text"}}) {
		_, why := parse(with(..extra))
		testing.expectf(t, why == "invalid mesh option", "%v gave %q", extra, why)
	}
	_, no_authorize := parse({"--agent", "claude-code", "--executable", "/e", "--home", "/h"})
	testing.expect_value(t, no_authorize, "--authorize-launch is required")
	_, no_agent := parse({"--authorize-launch"})
	testing.expect_value(t, no_agent, "--agent and --executable are required")
	_, no_home := parse({"--authorize-launch", "--agent", "codex", "--executable", "/e"})
	testing.expect_value(t, no_home, "--home is required for this agent")
	free_all(context.temp_allocator)
}

@(test)
claims_only_the_agent_form :: proc(t: ^testing.T) {
	testing.expect(t, !claims({"serve"}))
	testing.expect(t, !claims({"serve", "now"}))
	testing.expect(t, !claims({"serve", "--bogus", "x"}))
	testing.expect(t, claims({"serve", "--agent", "x"}))
	testing.expect(t, claims({"serve", "--authorize-launch"}))
	testing.expect(t, !claims({"init", "--agent", "x"}))
	testing.expect(t, !claims({}))
}
