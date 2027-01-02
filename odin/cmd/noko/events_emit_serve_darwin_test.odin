#+test
#+build darwin
package main

import "core:c"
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

// ---------------------------------------------------------------------------
// A private log directory and the scripted rule. No catalog, home or agent of
// the user is read.
// ---------------------------------------------------------------------------

// lifetime: run and config point into the box, so it is never copied.
Ees_Box :: struct {
	path:    [1024]u8,
	length:  int,
	arena:   virtual.Arena,
	config:  Ees_Config,
	run:     Ees_Run,
	faults:  Ees_Faults,
	rules:   [2]Ees_Rule,
}

ees_box_path :: proc(box: ^Ees_Box) -> string {
	return string(box.path[:box.length])
}

ees_box_open :: proc(t: ^testing.T, box: ^Ees_Box) -> bool {
	base := ees_env("TMPDIR")
	if !ees_absolute(base) {
		base = "/tmp"
	}
	template: [1024]u8
	n := copy(template[:len(template) - 1], base)
	n += copy(template[n:len(template) - 1], "/noko-ees.XXXXXX")
	resolved: [1024]u8 // PATH_MAX on Darwin
	if posix.mkdtemp(raw_data(template[:])) == nil ||
	   posix.realpath(cstring(raw_data(template[:])), raw_data(resolved[:])) == nil {
		testing.expect(t, false, "cannot create the fixture")
		return false
	}
	box.length = copy(box.path[:len(box.path) - 1], string(cstring(raw_data(resolved[:]))))
	box.config.root_fd = i32(posix.open(cstring(raw_data(box.path[:])), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if box.config.root_fd < 0 || virtual.arena_init_growing(&box.arena) != nil {
		testing.expect(t, false, "cannot open the fixture")
		return false
	}
	empty := `{}`
	parsed: bool
	box.config.doc, parsed = evs.parse(transmute([]u8)empty, virtual.arena_allocator(&box.arena))
	testing.expect(t, parsed)
	box.rules = {{id = "r1", source = "hook", workflow = "w"}, {id = "r2", source = "hook", workflow = "w"}}
	box.faults = {dispatch = true}
	box.run = {config = &box.config, mode = .Emit, fault = &box.faults}
	box.run.agents.home = ees_box_path(box)
	return parsed
}

ees_box_close :: proc(box: ^Ees_Box) {
	_ = posix.close(posix.FD(box.config.root_fd))
	_ = os.remove_all(ees_box_path(box))
	virtual.arena_destroy(&box.arena)
}

Ees_Shot :: struct {
	done:      Ees_Done,
	count:     int,
	duplicate: [2]bool,
	outcome:   [2]evs.Outcome,
	unrelated: bool, // an item of another event or rule
	reached:   bool, // the refused allocation was asked for
}

// One emit of an event as the host makes it, with the first rules of the box.
ees_box_emit :: proc(box: ^Ees_Box, event: string, rules := 1, fail_at := 0) -> (shot: Ees_Shot) {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		shot.done = .Memory
		return
	}
	defer virtual.arena_destroy(&arena)
	refusing := Ees_Refusing{backing = virtual.arena_allocator(&arena), fail_at = fail_at}
	guard: Ees_Guard
	allocator := ees_guard_init(&guard, ees_refusing_allocator(&refusing))
	body := `{}`
	events, parsed := evs.parse(transmute([]u8)body, allocator)
	if !parsed {
		shot.done, shot.reached = .Memory, fail_at > 0 && refusing.calls >= fail_at
		return
	}
	envelope := evs.Envelope{source_id = "hook", event_id = event, occurred_at = 1}
	rendered := evs.writer(allocator)
	evs.render_envelope(&events, envelope, &rendered)
	items, _, done := ees_process(&box.run, box.rules[:rules], &events, envelope, string(rendered.bytes[:]), &guard)
	shot.done = done
	shot.count = len(items)
	for item, i in items {
		if i < len(shot.duplicate) {
			shot.duplicate[i], shot.outcome[i] = item.duplicate, item.receipt.outcome
			shot.unrelated ||= item.receipt.event_id != event || item.receipt.rule_id != box.rules[i].id
		}
	}
	shot.reached = fail_at > 0 && refusing.calls >= fail_at
	return
}

// The whole log, from context.temp_allocator.
ees_box_log :: proc(box: ^Ees_Box) -> string {
	path := strings.concatenate({ees_box_path(box), "/receipts.jsonl"}, context.temp_allocator)
	data, err := os.read_entire_file(path, context.temp_allocator)
	return "" if err != nil else string(data)
}

ees_box_size :: proc(box: ^Ees_Box) -> int {
	fd := posix.openat(posix.FD(box.config.root_fd), "receipts.jsonl", {.NOFOLLOW, .CLOEXEC}, {})
	if fd < 0 {
		return -1
	}
	defer posix.close(fd)
	st: posix.stat_t
	return int(st.st_size) if posix.fstat(fd, &st) == .OK else -1
}

// Replaces the log with padding empty lines, which a reader skips, then tail.
ees_box_write :: proc(t: ^testing.T, box: ^Ees_Box, padding: int, tail: string) {
	fd := posix.openat(posix.FD(box.config.root_fd), "receipts.jsonl", {.WRONLY, .CREAT, .TRUNC, .CLOEXEC},
		transmute(posix.mode_t)u16(0o600))
	if fd < 0 {
		testing.expect(t, false, "cannot write the log")
		return
	}
	defer posix.close(fd)
	block: [65536]u8
	mem.set(&block, '\n', len(block))
	left := padding
	for left > 0 {
		n := posix.write(fd, raw_data(block[:]), c.size_t(min(left, len(block))))
		if n <= 0 {
			testing.expect(t, false, "cannot pad the log")
			return
		}
		left -= int(n)
	}
	rest := transmute([]u8)tail
	testing.expect(t, len(rest) == 0 || posix.write(fd, raw_data(rest), c.size_t(len(rest))) == len(rest))
}

// ---------------------------------------------------------------------------
// Refused allocations
// ---------------------------------------------------------------------------

@(private = "file")
CORRECTED :: `{"agent_access":"none","envelope":{"event_id":"e2","occurred_at":1,"payload":{},"source_id":"hook"},` +
	`"event_id":"e2","outcome":{"kind":"failed","reason":"agent run was not recorded"},` +
	`"receipt_id":"evt-00000000000000000000000000000000","rule_id":"r1","source_id":"hook"}` + "\n"

// Two earlier events, a correction of the second and one rule that is new.
@(test)
refused_allocations_never_repeat_a_dispatch :: proc(t: ^testing.T) {
	box: Ees_Box
	if !ees_box_open(t, &box) {
		return
	}
	defer ees_box_close(&box)
	testing.expect_value(t, ees_box_emit(&box, "e1").done, Ees_Done.Ok)
	testing.expect_value(t, ees_box_emit(&box, "e2").done, Ees_Done.Ok)
	prior := strings.concatenate({ees_box_log(&box), CORRECTED}, context.temp_allocator)
	executed := box.faults.executed
	finished := false
	for at in 1 ..< 4096 {
		ees_box_write(t, &box, 0, prior)
		shot := ees_box_emit(&box, "e2", 2, at)
		testing.expect(t, !shot.unrelated)
		if shot.done != .Ok {
			testing.expectf(t, box.faults.executed == executed, "allocation %d: ran after a refusal", at)
			testing.expectf(t, ees_box_size(&box) == len(prior), "allocation %d: wrote after a refusal", at)
			continue
		}
		testing.expectf(t, box.faults.executed == executed + 1, "allocation %d: %d runs", at, box.faults.executed - executed)
		testing.expect_value(t, shot.count, 2)
		testing.expect(t, shot.duplicate[0] && !shot.duplicate[1])
		testing.expect_value(t, shot.outcome[0], evs.Outcome.Failed)
		executed = box.faults.executed
		// Nothing was refused any more: the repeat answers with the last receipts.
		repeat := ees_box_emit(&box, "e2", 2)
		testing.expect(t, repeat.done == .Ok && repeat.duplicate[0] && repeat.duplicate[1])
		testing.expect_value(t, repeat.outcome[0], evs.Outcome.Failed)
		testing.expect_value(t, repeat.outcome[1], evs.Outcome.Dispatched)
		testing.expect_value(t, box.faults.executed, executed)
		if !shot.reached {
			finished = true
			break
		}
	}
	testing.expect(t, finished, "the sweep never passed the last allocation")
}

@(private = "file")
THREE_RULES :: `{"sources":[{"kind":"webhook","id":"hook"}],"rules":[` +
	`{"id":"a","source":"hook","workflow":"wa","input_template":{"k":"a"}},` +
	`{"id":"b","source":"hook","workflow":"wb","input_template":{"k":"b"}},` +
	`{"id":"c","source":"hook","workflow":"wc","input_template":{"k":"c"}}]}`

// Every refusal stops the load. A load that succeeds pairs each rule with the
// template of its own object.
@(test)
refused_allocations_never_shift_a_template :: proc(t: ^testing.T) {
	box: Ees_Box
	if !ees_box_open(t, &box) {
		return
	}
	defer ees_box_close(&box)
	loaded := false
	for at in 1 ..< 4096 {
		arena: virtual.Arena
		if virtual.arena_init_growing(&arena) != nil {
			testing.expect(t, false)
			return
		}
		defer virtual.arena_destroy(&arena)
		refusing := Ees_Refusing{backing = virtual.arena_allocator(&arena), fail_at = at}
		guard: Ees_Guard
		_ = ees_guard_init(&guard, ees_refusing_allocator(&refusing))
		config := Ees_Config{root = ees_box_path(&box), root_fd = -1}
		text := THREE_RULES
		reason := ees_bind_config(&config, transmute([]u8)text, &guard)
		reached := refusing.calls >= at
		if reason != "" {
			testing.expectf(t, reached, "allocation %d: %s", at, reason)
			continue
		}
		testing.expect_value(t, len(config.rules), 3)
		for rule in config.rules {
			value, found := evs.member(&config.doc, rule.template, "k")
			testing.expectf(t, found && config.doc.nodes[value].text == rule.id, "allocation %d: rule %s", at, rule.id)
		}
		if !reached {
			loaded = true
			break
		}
	}
	testing.expect(t, loaded, "the sweep never passed the last allocation")
}

// ---------------------------------------------------------------------------
// The log limit
// ---------------------------------------------------------------------------

@(test)
full_log_refuses_before_the_effect :: proc(t: ^testing.T) {
	box: Ees_Box
	if !ees_box_open(t, &box) {
		return
	}
	defer ees_box_close(&box)
	testing.expect_value(t, ees_box_emit(&box, "e1").done, Ees_Done.Ok)
	line := strings.clone(ees_box_log(&box), context.temp_allocator)
	testing.expect(t, len(line) > 0)

	// One byte over.
	ees_box_write(t, &box, EES_MAX_LOG - len(line) + 1, "")
	before := box.faults.executed
	testing.expect_value(t, ees_box_emit(&box, "e1").done, Ees_Done.Full)
	testing.expect_value(t, box.faults.executed, before)
	testing.expect_value(t, ees_box_size(&box), EES_MAX_LOG - len(line) + 1)

	// Exactly full. The log opens again, knows the event and takes no other.
	ees_box_write(t, &box, EES_MAX_LOG - len(line), "")
	testing.expect_value(t, ees_box_emit(&box, "e1").done, Ees_Done.Ok)
	testing.expect_value(t, ees_box_size(&box), EES_MAX_LOG)
	repeat := ees_box_emit(&box, "e1")
	testing.expect(t, repeat.done == .Ok && repeat.duplicate[0])
	testing.expect_value(t, ees_box_emit(&box, "e2").done, Ees_Done.Full)
	testing.expect_value(t, box.faults.executed, before + 1)
	testing.expect_value(t, ees_box_size(&box), EES_MAX_LOG)

	// A valid last record without its line feed needs one byte more.
	record := line[:len(line) - 1]
	separated := EES_MAX_LOG - len(record) - 1 - len(line)
	ees_box_write(t, &box, separated + 1, record)
	testing.expect_value(t, ees_box_emit(&box, "e2").done, Ees_Done.Full)
	testing.expect_value(t, box.faults.executed, before + 1)
	ees_box_write(t, &box, separated, record)
	testing.expect_value(t, ees_box_emit(&box, "e2").done, Ees_Done.Ok)
	testing.expect_value(t, ees_box_size(&box), EES_MAX_LOG)
	testing.expect_value(t, box.faults.executed, before + 2)
}

// ---------------------------------------------------------------------------
// Incomplete writes
// ---------------------------------------------------------------------------

@(test)
incomplete_appends_are_cut_or_reported :: proc(t: ^testing.T) {
	box: Ees_Box
	if !ees_box_open(t, &box) {
		return
	}
	defer ees_box_close(&box)
	testing.expect_value(t, ees_box_emit(&box, "e1").done, Ees_Done.Ok)
	first := strings.clone(ees_box_log(&box), context.temp_allocator)

	// An interrupted write goes on.
	box.faults = {dispatch = true, fail_append = 1, short = 10, error = .EINTR}
	testing.expect_value(t, ees_box_emit(&box, "e2").done, Ees_Done.Ok)
	testing.expect(t, box.faults.delivered)
	repeat := ees_box_emit(&box, "e2")
	testing.expect(t, repeat.done == .Ok && repeat.duplicate[0])
	ees_box_write(t, &box, 0, first)

	// No space after a short write: the log ends where it did. The workflow had
	// run, which the result says.
	box.faults = {dispatch = true, fail_append = 1, short = 10, error = .ENOSPC}
	testing.expect_value(t, ees_box_emit(&box, "e2").done, Ees_Done.Unrecorded)
	testing.expect_value(t, box.faults.executed, 1)
	testing.expect_value(t, ees_box_log(&box), first)

	// The same before any effect is an unavailable log.
	box.run.opts.read_only = true
	box.faults = {dispatch = true, fail_append = 1, short = 10, error = .ENOSPC}
	testing.expect_value(t, ees_box_emit(&box, "e2").done, Ees_Done.Log_Failed)
	testing.expect_value(t, ees_box_log(&box), first)
	box.run.opts.read_only = false

	// A whole record that was not synced stays, so it is not run again. Only the
	// sync fails: the write is complete and nothing is cut.
	box.faults = {dispatch = true, fail_append = 1, sync = true}
	testing.expect_value(t, ees_box_emit(&box, "e2").done, Ees_Done.Uncertain)
	testing.expect(t, box.faults.failed_syncs == 1 && box.faults.write_errors == 0)
	testing.expect(t, box.faults.short_writes == 0 && box.faults.cuts == 0)
	whole := ees_box_log(&box)
	testing.expect(t, strings.has_prefix(whole, first) && strings.has_suffix(whole, "\n"))
	testing.expect_value(t, strings.count(whole, "\n"), 2)
	box.faults = {dispatch = true}
	kept := ees_box_emit(&box, "e2")
	testing.expect(t, kept.done == .Ok && kept.duplicate[0])
	testing.expect_value(t, box.faults.executed, 0)

	// The cut works but cannot be synced, after the workflow ran. The report says
	// that sending the event again may run it again, and so it does.
	combined := Ees_Faults{dispatch = true, fail_append = 1, short = 10, error = .ENOSPC, sync = true}
	ees_box_write(t, &box, 0, first)
	box.faults = combined
	shot := ees_box_emit(&box, "e2")
	testing.expect_value(t, shot.done, Ees_Done.Cut_Unconfirmed_After_Run)
	testing.expect(t, box.faults.short_writes == 1 && box.faults.write_errors == 1)
	testing.expect(t, box.faults.cuts == 1 && box.faults.failed_syncs == 1)
	testing.expect_value(t, box.faults.executed, 1)
	testing.expect_value(t, ees_box_log(&box), first)
	reason, code := ees_done_reason(shot.done)
	testing.expect(t, strings.contains(reason, "may run it again"), reason)
	testing.expect_value(t, code, "effect_unrecorded_recovery_unconfirmed")
	box.faults = {dispatch = true}
	old := ees_box_emit(&box, "e1")
	testing.expect(t, old.done == .Ok && old.duplicate[0])
	testing.expect_value(t, box.faults.executed, 0)
	fresh := ees_box_emit(&box, "e2")
	testing.expect(t, fresh.done == .Ok && !fresh.duplicate[0])
	testing.expect_value(t, box.faults.executed, 1)

	// The same before any effect makes no claim about a run.
	ees_box_write(t, &box, 0, first)
	box.run.opts.read_only = true
	box.faults = combined
	testing.expect_value(t, ees_box_emit(&box, "e2").done, Ees_Done.Cut_Unconfirmed)
	testing.expect_value(t, box.faults.executed, 0)
	testing.expect_value(t, ees_box_log(&box), first)
	box.run.opts.read_only = false

	// The HTTP answer carries the same risk.
	box.config.sources = make([dynamic]Ees_Source, context.temp_allocator)
	box.config.rules = make([dynamic]Ees_Rule, context.temp_allocator)
	append(&box.config.sources, Ees_Source{id = "hook"})
	append(&box.config.rules, box.rules[0])
	server := new(Ees_Server, context.temp_allocator)
	server.run = box.run
	server.run.mode = .Serve
	box.faults = combined
	body := `{"source_id":"hook","event_id":"e2","payload":{}}`
	reply := ees_intake(server, transmute([]u8)body, context.temp_allocator)
	testing.expect_value(t, reply.status, 500)
	testing.expect_value(t, reply.body, `{"error":"effect_unrecorded_recovery_unconfirmed"}`)
	testing.expect_value(t, box.faults.executed, 1)
	testing.expect_value(t, ees_box_log(&box), first)

	// The cut fails too: the log is damaged and nothing more runs.
	box.faults = {dispatch = true, fail_append = 1, short = 10, error = .ENOSPC, truncate = true}
	damaged := ees_box_emit(&box, "e2")
	testing.expect_value(t, damaged.done, Ees_Done.Torn_After_Run)
	testing.expect(t, box.faults.cuts == 1 && box.faults.executed == 1)
	warning, damaged_code := ees_done_reason(damaged.done)
	testing.expect(t, strings.contains(warning, "may run it again"), warning)
	testing.expect_value(t, damaged_code, "effect_unrecorded_log_damaged")
	testing.expect_value(t, ees_box_size(&box), len(first) + 10)
	box.faults = {dispatch = true}
	testing.expect_value(t, ees_box_emit(&box, "e1").done, Ees_Done.Log_Failed)
	testing.expect_value(t, box.faults.executed, 0)
}

// A cut that fails does not always leave a log that is refused. What remains
// decides whether the event is known, and the report warns in both cases.
@(test)
failed_cuts_can_leave_a_readable_log :: proc(t: ^testing.T) {
	box: Ees_Box
	if !ees_box_open(t, &box) {
		return
	}
	defer ees_box_close(&box)
	testing.expect_value(t, ees_box_emit(&box, "e1").done, Ees_Done.Ok)
	first := strings.clone(ees_box_log(&box), context.temp_allocator)
	testing.expect(t, strings.has_suffix(first, "\n"))
	bare := first[:len(first) - 1]

	// The record of e2 is as long as that of e1, so the append is the missing
	// separator, len(bare) bytes of record and a line feed.
	for whole in ([]bool{false, true}) {
		ees_box_write(t, &box, 0, bare)
		short := 1 + len(bare) if whole else 1
		box.faults = {dispatch = true, fail_append = 1, short = short, error = .ENOSPC, truncate = true}
		damaged := ees_box_emit(&box, "e2")
		testing.expect_value(t, damaged.done, Ees_Done.Torn_After_Run)
		testing.expect(t, box.faults.short_writes == 1 && box.faults.write_errors == 1 && box.faults.cuts == 1)
		testing.expect_value(t, box.faults.executed, 1)
		reason, code := ees_done_reason(damaged.done)
		testing.expect(t, strings.contains(reason, "may be damaged"), reason)
		testing.expect(t, strings.contains(reason, "even at once, may run it again"), reason)
		testing.expect_value(t, code, "effect_unrecorded_log_damaged")
		testing.expect_value(t, ees_box_size(&box), len(bare) + short)

		// Reopened: the earlier event is known either way.
		box.faults = {dispatch = true}
		old := ees_box_emit(&box, "e1")
		testing.expect(t, old.done == .Ok && old.duplicate[0])
		testing.expect_value(t, box.faults.executed, 0)
		again := ees_box_emit(&box, "e2")
		testing.expect_value(t, again.done, Ees_Done.Ok)
		testing.expect_value(t, again.duplicate[0], whole)
		testing.expect_value(t, box.faults.executed, 0 if whole else 1)
	}
}

// ---------------------------------------------------------------------------
// The reader's node limit
// ---------------------------------------------------------------------------

// An array of count zeros between prefix and suffix, from context.temp_allocator.
@(private = "file")
ees_zeros :: proc(count: int, prefix := "", suffix := "") -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, prefix)
	strings.write_byte(&b, '[')
	for i in 0 ..< count {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_byte(&b, '0')
	}
	strings.write_byte(&b, ']')
	strings.write_string(&b, suffix)
	return strings.to_string(b)
}

// One emit of this event file, as ees_emit makes it, but read under the larger
// limit of the log so that a payload past the limit of an event gets here.
@(private = "file")
ees_box_emit_body :: proc(box: ^Ees_Box, event, body: string) -> (done: Ees_Done, duplicate: bool) {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return .Memory, false
	}
	defer virtual.arena_destroy(&arena)
	guard: Ees_Guard
	allocator := ees_guard_init(&guard, virtual.arena_allocator(&arena))
	events, parsed := evs.parse(transmute([]u8)body, allocator, max_nodes = evs.MAX_RECEIPT_NODES)
	if !parsed {
		return .Memory, false
	}
	envelope := evs.envelope_for_emit(&events, "hook", event, 1)
	rendered := evs.writer(allocator)
	evs.render_envelope(&events, envelope, &rendered)
	items: [dynamic]Ees_Item
	items, _, done = ees_process(&box.run, box.rules[:1], &events, envelope, string(rendered.bytes[:]), &guard)
	return done, len(items) == 1 && items[0].duplicate
}

// A receipt is read back with room for the values it adds, so every payload that
// an event may have is taken. The largest array of zeros has 65536 - 1 of them.
// Anything larger is refused before anything is done.
@(test)
payloads_past_the_reader_limit_are_refused_before_any_effect :: proc(t: ^testing.T) {
	box: Ees_Box
	if !ees_box_open(t, &box) {
		return
	}
	defer ees_box_close(&box)
	LARGEST :: 65535
	largest := ees_zeros(LARGEST)
	over := ees_zeros(LARGEST + 1)

	done, duplicate := ees_box_emit_body(&box, "big", largest)
	testing.expect(t, done == .Ok && !duplicate)
	testing.expect_value(t, box.faults.executed, 1)
	// The log reads again.
	done, duplicate = ees_box_emit_body(&box, "big", largest)
	testing.expect(t, done == .Ok && duplicate)

	// An agent run writes the dispatch and then its correction.
	box.faults = {dispatch = true, launch = true}
	done, duplicate = ees_box_emit_body(&box, "agent", largest)
	testing.expect(t, done == .Ok && !duplicate)
	testing.expect_value(t, box.faults.spawned, 1)
	done, duplicate = ees_box_emit_body(&box, "agent", largest)
	testing.expect(t, done == .Ok && duplicate)
	testing.expect_value(t, box.faults.spawned, 1)

	prior := strings.clone(ees_box_log(&box), context.temp_allocator)
	// A run here, an agent launch and a skipped receipt.
	for kind in 0 ..< 3 {
		box.faults = {dispatch = true, launch = kind == 1}
		box.run.opts.read_only = kind == 2
		done, _ = ees_box_emit_body(&box, "over", over)
		testing.expectf(t, done == .Too_Large, "case %d: %v", kind, done)
		testing.expect(t, box.faults.executed == 0 && box.faults.spawned == 0 && box.faults.appends == 0)
		testing.expectf(t, ees_box_log(&box) == prior, "case %d: the log changed", kind)
	}
	box.run.opts.read_only = false
	box.faults = {dispatch = true}

	// A recorded event answers whatever comes with it now.
	done, duplicate = ees_box_emit_body(&box, "big", over)
	testing.expect(t, done == .Ok && duplicate)
	// A read only server writes nothing, so it has nothing to refuse.
	box.run.mode, box.run.opts.read_only = .Serve, true
	done, duplicate = ees_box_emit_body(&box, "over", over)
	testing.expect(t, done == .Ok && !duplicate)
	testing.expect(t, ees_box_log(&box) == prior)
	box.run.mode, box.run.opts.read_only = .Emit, false

	// Only the payload is kept, so only it counts.
	wrapped := ees_zeros(LARGEST, `{"source_id":"hook","event_id":"wrapped","occurred_at":1,"payload":{},"ignored":`, "}")
	done, duplicate = ees_box_emit_body(&box, "unused", wrapped)
	testing.expect(t, done == .Ok && !duplicate)
	testing.expect_value(t, box.faults.executed, 1)
	done, duplicate = ees_box_emit_body(&box, "unused", wrapped)
	testing.expect(t, done == .Ok && duplicate)

	// The server says which request cannot be recorded.
	box.config.sources = make([dynamic]Ees_Source, context.temp_allocator)
	box.config.rules = make([dynamic]Ees_Rule, context.temp_allocator)
	append(&box.config.sources, Ees_Source{id = "hook"})
	append(&box.config.rules, box.rules[0])
	server := new(Ees_Server, context.temp_allocator)
	server.run = box.run
	server.run.mode = .Serve
	recorded := strings.clone(ees_box_log(&box), context.temp_allocator)
	// Three members and the array leave 65536 - 4 zeros. One more is no event.
	body := ees_zeros(65533, `{"source_id":"hook","event_id":"http","payload":`, "}")
	reply := ees_intake(server, transmute([]u8)body, context.temp_allocator)
	testing.expect_value(t, reply.status, 400)
	testing.expect_value(t, reply.body, `{"error":"bad_request"}`)
	testing.expect(t, ees_box_log(&box) == recorded)
	body = ees_zeros(65532, `{"source_id":"hook","event_id":"http","payload":`, "}")
	reply = ees_intake(server, transmute([]u8)body, context.temp_allocator)
	testing.expect_value(t, reply.status, 200)
	testing.expect_value(t, strings.count(ees_box_log(&box), "\n"), strings.count(recorded, "\n") + 1)
	_, code := ees_done_reason(.Too_Large)
	testing.expect_value(t, code, "payload_too_large")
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
		guard: Ees_Guard
		_ = ees_guard_init(&guard, ees_refusing_allocator(&r))
		reason := ees_bind_config(&config, transmute([]u8)string(text), &guard)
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
			guard: Ees_Guard
			_ = ees_guard_init(&guard, allocator)
			items, suppressed, done := ees_process(&run, rules, &events, envelope, string(rendered.bytes[:]), &guard)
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
		guard: Ees_Guard
		_ = ees_guard_init(&guard, virtual.arena_allocator(&arena))
		if !testing.expect_value(t, ees_bind_config(&config, transmute([]u8)string(text), &guard), "") {return}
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


@(test)
events_redispatch_receipt_capacity :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
	defer virtual.arena_destroy(&arena)
	guard: Ees_Guard
	allocator := ees_guard_init(&guard, virtual.arena_allocator(&arena))
	request := evs.digest_fields({"capacity"})
	id, name := evs.redispatch_id(&request), evs.digest_text(request)
	session := ees_local_session(string(id[:]), allocator)
	row := evs.Receipt{
		receipt_id = string(id[:]), original_receipt_id = "parent\"escaped", request_digest = string(name[:]),
		source_id = "hook", event_id = "e", rule_id = "r",
		envelope = `{"event_id":"e","occurred_at":1,"payload":{},"source_id":"hook"}`,
		outcome = .Dispatched, detail = session, agent_access = .None,
	}
	line := evs.writer(allocator)
	evs.render_receipt(&line, row)
	testing.expect(t, !line.failed)
	required := len(line.bytes) + 2 // absent old LF, then new receipt and LF
	log := Ees_Log{fd = -1, needs_lf = true, size = evs.MAX_LOG_BYTES - required, line = evs.writer(allocator)}
	frame := Rd_Frame{access = .None}
	testing.expect(t, rd_room(&log, &guard, row, frame, session))
	log.size += 1
	testing.expect(t, !rd_room(&log, &guard, row, frame, session))
}


@(test)
events_redispatch_preflight_allocation_refusals :: proc(t: ^testing.T) {
	request := evs.digest_fields({"allocation-control"})
	id, hash := evs.redispatch_id(&request), evs.digest_text(request)
	receipt := evs.Receipt{
		receipt_id = string(id[:]), original_receipt_id = "receipt", request_digest = string(hash[:]),
		envelope = `{"event_id":"e","occurred_at":1,"payload":{},"source_id":"hook"}`,
		source_id = "hook", event_id = "e", rule_id = "r", agent_access = .None,
	}
	for at in 1 ..= 1000 {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
		defer virtual.arena_destroy(&arena)
		refusing := Ees_Refusing{backing = virtual.arena_allocator(&arena), fail_at = at}
		guard: Ees_Guard
		allocator := ees_guard_init(&guard, ees_refusing_allocator(&refusing))
		log := Ees_Log{fd = -1, line = evs.writer(allocator)}
		admitted := rd_room(&log, &guard, receipt, Rd_Frame{access = .None}, "local-01234567890123456789012345678901")
		if !refusing.refused {
			testing.expect(t, admitted)
			return
		}
		if !testing.expectf(t, !admitted, "redispatch accepted refused allocation %d", at) do return
	}
	testing.fail_now(t, "redispatch never finished preflight")
}
