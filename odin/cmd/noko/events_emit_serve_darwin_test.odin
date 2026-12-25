#+test
#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import evs "../../eventsserve"
import hookintake "../../hookintake"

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

// A complete envelope or a bare array of zeros that is exactly the input cap.
@(private = "file")
ees_zeros_event :: proc(count: int, wrapped: bool, allocator: mem.Allocator) -> []u8 {
	out := strings.builder_make(allocator)
	if wrapped {
		strings.write_string(&out, `{"event_id":"big","occurred_at":1,"source_id":"hook","payload":`)
	}
	strings.write_byte(&out, '[')
	for i in 0 ..< count {
		strings.write_string(&out, ",0" if i > 0 else "0")
	}
	strings.write_byte(&out, ']')
	if wrapped {
		strings.write_byte(&out, '}')
	}
	return out.buf[:]
}

@(test)
events_emit_reopens_the_log_of_the_largest_admitted_event :: proc(t: ^testing.T) {
	hookintake.stop_clear()
	for each in ([2]struct { count: int, wrapped: bool }{{65_535, false}, {65_531, true}}) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
		defer virtual.arena_destroy(&arena)
		allocator := virtual.arena_allocator(&arena)

		// A private folder below TMPDIR for the receipt log. It is left behind.
		base := os.get_env("TMPDIR", context.temp_allocator)
		path: [1024]u8
		text := fmt.bprintf(path[:len(path) - 1], "%s/events-emit-test.XXXXXXXX",
			strings.trim_suffix(base if base != "" else "/tmp", "/"))
		if !testing.expect(t, posix.mkdtemp(raw_data(path[:len(text) + 1])) != nil) {return}
		folder := posix.open(cstring(raw_data(path[:])), {.DIRECTORY, .CLOEXEC}, {})
		if !testing.expect(t, folder >= 0) {return}
		defer posix.close(folder)

		events, parsed := evs.parse(ees_zeros_event(each.count, each.wrapped, allocator), allocator)
		if !testing.expect(t, parsed) {return}
		envelope := evs.envelope_for_emit(&events, "hook", "big", 1)
		rendered := evs.writer(allocator)
		evs.render_envelope(&events, envelope, &rendered)
		config := Ees_Config{root_fd = i32(folder)}
		// A manual read only emit keeps the skipped receipt and starts nothing.
		run := Ees_Run{config = &config, opts = {read_only = true}, mode = .Emit}
		rules := []Ees_Rule{{id = "r", source = "hook"}}
		for attempt in 0 ..< 3 {
			items, suppressed, done := ees_process(&run, rules, &events, envelope, string(rendered.bytes[:]), allocator)
			testing.expect_value(t, done, Ees_Done.Ok)
			testing.expect(t, suppressed)
			if !testing.expect_value(t, len(items), 1) {return}
			testing.expect_value(t, items[0].duplicate, attempt > 0)
			testing.expect_value(t, items[0].receipt.outcome, evs.Outcome.Skipped)
			testing.expect_value(t, items[0].receipt.envelope, string(rendered.bytes[:]))
		}
	}
}

@(test)
events_serve_refuses_to_start_without_its_server_record :: proc(t: ^testing.T) {
	text := `{"sources":[{"kind":"webhook","id":"hook"}],"rules":[` +
		`{"id":"a","source":"hook","workflow":"one","input_template":{}}]}`
	// The serve path takes over both signals; the test runner keeps its own.
	interrupt, terminate: posix.sigaction_t
	posix.sigaction(.SIGINT, nil, &interrupt)
	posix.sigaction(.SIGTERM, nil, &terminate)
	defer posix.sigaction(.SIGINT, &interrupt, nil)
	defer posix.sigaction(.SIGTERM, &terminate, nil)
	// The first round refuses the server record, the second starts and is told
	// to stop, so it binds, reports ready and returns.
	for refuse in ([2]bool{true, false}) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
		defer virtual.arena_destroy(&arena)
		config := Ees_Config{root = "/nonexistent-events-root", root_fd = -1}
		if !testing.expect_value(t, ees_load_events(&config, transmute([]u8)string(text), virtual.arena_allocator(&arena)), "") {return}
		config.root_fd = i32(posix.open("/", {.DIRECTORY, .CLOEXEC}, {}))
		descriptor := config.root_fd
		if !testing.expect(t, descriptor >= 0) {return}
		r := Ees_Refusing{backing = virtual.arena_allocator(&arena), fail_at = 1 if refuse else 0}
		if refuse {
			hookintake.stop_clear()
		} else {
			hookintake.stop_request()
		}
		status := ees_serve_loaded(&config, {verb = .Serve}, mem.Allocator{ees_refusing_proc, &r})
		hookintake.stop_clear()
		testing.expect_value(t, config.root_fd, i32(-1))
		testing.expect_value(t, posix.fcntl(posix.FD(descriptor), .GETFD), i32(-1))
		if refuse {
			testing.expect_value(t, status, 1)
			testing.expect(t, r.refused && r.size == size_of(Ees_Server))
			// Nothing was built after it: no listener, ready record or dispatch.
			testing.expect_value(t, r.calls, 1)
		} else {
			testing.expect_value(t, status, 0)
			testing.expect(t, r.calls > 1)
		}
	}
}
