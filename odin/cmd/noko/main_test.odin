#+test
package main

import "core:strings"
import "core:testing"
import loopcli "../../loopcli"

// The four loop operations reach their own branch only because the earlier
// read dispatch does not claim them.
@(test)
loop_ops_words_stay_outside_loop_reads :: proc(t: ^testing.T) {
	for word in ([]string{"diff", "promote", "recover", "start"}) {
		testing.expectf(t, !loopcli.routed({word}), "loopcli claims %s", word)
	}
}

@(test)
plugin_exec_words_route_only_acquisition_verbs :: proc(t: ^testing.T) {
	for word in ([]string{"download", "action", "exec"}) {
		testing.expect(t, plugin_exec_word(word), word)
	}
	for word in ([]string{"config", "config-dir", "list", "install", "trust", "search"}) {
		testing.expect(t, !plugin_exec_word(word), word)
	}
}

// The two direct routes are exact, single and ahead of the agent fallback.
@(test)
direct_routes_precede_the_agent_fallback :: proc(t: ^testing.T) {
	source := #load("main.odin", string)
	fallback := strings.index(source, "aicli.process_main(args)")
	testing.expect(t, fallback > 0)
	for route in ([?]string{`args[1] == "run" {`, `args[1] == "workflow-call" {`}) {
		marker := strings.concatenate({"len(args) >= 2 && ", route}, context.temp_allocator)
		at := strings.index(source, marker)
		testing.expect(t, at > 0 && at < fallback, route)
		testing.expect_value(t, strings.count(source, marker), 1)
	}
}
