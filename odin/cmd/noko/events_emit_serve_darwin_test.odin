#+test
#+build darwin
package main

import "core:mem"
import "core:mem/virtual"
import "core:testing"
import evs "../../eventsserve"

@(test)
events_emit_serve_usage_and_help_exit_codes :: proc(t: ^testing.T) {
	testing.expect_value(t, events_emit_serve_main({"emit", "--help"}), 0)
	testing.expect_value(t, events_emit_serve_main({"serve", "-h"}), 0)
	testing.expect_value(t, events_emit_serve_main({"emit", "a", "b"}), 2)
	testing.expect_value(t, events_emit_serve_main({"serve", "--event-root", "x"}), 2)
}

@(test)
events_load_binds_each_rule_to_its_own_template :: proc(t: ^testing.T) {
	text := `{"sources":[{"kind":"webhook","id":"hook"}],"rules":[` +
		`{"id":"a","source":"hook","workflow":"one","input_template":{"text":"alpha"}},` +
		`{"id":"b","source":"hook","workflow":"two","input_template":{"text":"beta"}}]}`
	for fail_at := 1; ; fail_at += 1 {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
		defer virtual.arena_destroy(&arena)
		r := Ees_Refusing{backing = virtual.arena_allocator(&arena), fail_at = fail_at}
		config := Ees_Config{root = "/nonexistent-events-root", root_fd = -1}
		reason := ees_load_events(&config, transmute([]u8)string(text), mem.Allocator{ees_refusing_proc, &r})
		if !r.refused {
			testing.expect_value(t, reason, "")
			testing.expect_value(t, len(config.rules), 2)
			for rule, i in config.rules {
				testing.expect_value(t, rule.workflow, "one" if i == 0 else "two")
				n, found := evs.member(&config.doc, rule.template, "text")
				if testing.expect(t, found) {
					testing.expect_value(t, config.doc.nodes[n].text, "alpha" if i == 0 else "beta")
				}
			}
			return
		}
		testing.expectf(t, reason != "", "allocation %d was accepted with %d rules", fail_at, len(config.rules))
		if fail_at > 1000 {testing.fail_now(t, "the configuration never loaded")}
	}
}
