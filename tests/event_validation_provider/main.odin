package main

// Independent consumer of the two provider boundaries, visit_bytes and
// each_diagnostic. It guards parity with validate, checks every visit status,
// early stop, allocation faults and release of the input on every status.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import es "../../odin/eventschedules"
import esf "../../odin/eventschedulefile"

expect :: proc(ok: bool, why: string, loc := #caller_location) {
	if !ok {
		fmt.eprintln("event validation provider consumer:", why, loc)
		os.exit(1)
	}
}

// Counts live allocations and fails after a chosen number of them.
Faulty :: struct {
	backing:   mem.Allocator,
	remaining: int,
	live:      int,
}

faulty_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Faulty)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if f.remaining == 0 {
			return nil, .Out_Of_Memory
		}
		f.remaining -= 1
		out, err := f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
		if err == nil && len(out) > 0 {
			f.live += 1
		}
		return out, err
	case .Free:
		if old_memory != nil {
			f.live -= 1
		}
	case .Query_Features, .Query_Info:
	case:
		expect(false, "unexpected allocator mode")
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

Seen :: struct {
	visits:   int,
	root:     string,
	elements: [dynamic]string,
	stop_at:  int,
}

emit :: proc(d: es.Diagnostic, user: rawptr) -> bool {
	seen := (^Seen)(user)
	append(&seen.elements, strings.concatenate({d.message, d.subject}))
	return seen.stop_at == 0 || len(seen.elements) < seen.stop_at
}

visitor :: proc(config: ^es.Config, user: rawptr) {
	seen := (^Seen)(user)
	seen.visits += 1
	buffer: [64 * 1024]u8
	report := es.Report{buf = buffer[:]}
	valid := es.validate(config, seen.root, &report)
	complete := es.each_diagnostic(config, seen.root, emit, user)
	if seen.stop_at != 0 {
		expect(!complete && len(seen.elements) == seen.stop_at, "early stop was ignored")
		return
	}
	expect(complete, "walk did not complete")
	expect(len(seen.elements) == report.count, "emitted count differs from validate")
	expect(strings.join(seen.elements[:], "; ", context.temp_allocator) == es.report_text(&report), "text differs from validate")
	expect((len(seen.elements) == 0) == valid, "zero emissions differ from a valid result")
}

clear_seen :: proc(seen: ^Seen) {
	for element in seen.elements {
		delete(element)
	}
	delete(seen.elements)
	seen^ = {}
}

visit :: proc(text: string, seen: ^Seen) -> esf.Visit_Status {
	data := make([]u8, len(text))
	copy(data, text)
	return esf.visit_bytes(data, visitor, seen)
}

check :: proc(text, root: string, want: []string) {
	seen := Seen{root = root}
	defer clear_seen(&seen)
	expect(visit(text, &seen) == .Ok && seen.visits == 1, text)
	if !slice.equal(seen.elements[:], want) {
		fmt.eprintln("got", seen.elements[:], "want", want)
		expect(false, "diagnostic array differs")
	}
}

DELIMITED :: `{"sources":[{"kind":"webhook","id":"a; b"},{"kind":"webhook","id":"a; b"}],"rules":[` +
	`{"id":"r; s","source":"a; b","workflow":"w","input_template":{}},` +
	`{"id":"r; s","source":"no; pe","workflow":"w","input_template":["{{x; y}}","{{ event.id }}","{{open"]}],` +
	`"env_names":["a; b","OK_1"]}`

EVERY :: `{"sources":[{"kind":"webhook","id":"h","overlapPolicy":"skip"},{"kind":"custom","id":"c"},` +
	`{"kind":"chat-sdk","id":"c"},{"kind":"webhooky","id":"w","fetch_uuid":"_"},` +
	`{"kind":"cron","id":"t","schedule":"nope"}],"rules":[` +
	`{"id":"r","source":"gone","workflow":"w","input_template":"{{bad}}{{"},` +
	`{"id":"r","source":"h","workflow":"w","input_template":null}],"env_names":["x"]}`

main :: proc() {
	check(`{"sources":[],"rules":[]}`, "/r", {})
	check(`{"sources":[],"rules":[]}`, "relative", {"event root must be absolute"})
	check(DELIMITED, "/r", {
		"duplicate source id: a; b", "duplicate rule id: r; s", "unknown source: no; pe",
		"unresolved template reference: x; y", "unclosed template reference", "invalid environment name: a; b",
	})
	check(EVERY, "", {
		"event root must be absolute", "overlapPolicy is only valid for cron sources", "unsupported source kind",
		"duplicate source id: c", "unsupported source kind", "invalid webhooky source configuration",
		"invalid cron schedule", "unknown source: gone", "unresolved template reference: bad",
		"unclosed template reference", "duplicate rule id: r", "invalid environment name: x",
	})

	stopped := Seen{root = "", stop_at = 2}
	expect(visit(EVERY, &stopped) == .Ok && stopped.visits == 1, "early stop visit")
	clear_seen(&stopped)

	tracking := Faulty{backing = context.allocator, remaining = max(int)}
	allocator := mem.Allocator{faulty_proc, &tracking}
	LIMIT :: 1 << 20
	Case :: struct {
		size:   int,
		body:   string,
		status: esf.Visit_Status,
	}
	cases := []Case {
		{0, `{"sources":[],"rules":[]}`, .Ok},
		{LIMIT, `{"sources":[],"rules":[]}`, .Ok},
		{LIMIT + 1, `{"sources":[],"rules":[]}`, .Invalid},
		{0, `{`, .Invalid},
		{0, `[]`, .Invalid},
	}
	for each in cases {
		size := max(each.size, len(each.body))
		data := make([]u8, size, allocator)
		for &b in data {
			b = ' '
		}
		copy(data, each.body)
		seen := Seen{root = "/r"}
		status := esf.visit_bytes(data, visitor, &seen, allocator)
		expect(status == each.status, "visit status")
		expect(seen.visits == (1 if status == .Ok else 0), "visitor call count")
		expect(tracking.live == 0, "input or decoder memory leaked")
		clear_seen(&seen)
	}

	// Every allocation failure point reports Out_Of_Memory and releases all.
	faults := 0
	for budget := 0; ; budget += 1 {
		expect(budget < 64, "allocation faults did not end")
		tracking.remaining = max(int)
		data := make([]u8, len(DELIMITED), allocator)
		copy(data, DELIMITED)
		tracking.remaining = budget
		seen := Seen{root = "/r"}
		status := esf.visit_bytes(data, visitor, &seen, allocator)
		expect(tracking.live == 0, "a fault leaked memory")
		visits := seen.visits
		clear_seen(&seen)
		if status == .Ok {
			expect(visits == 1, "restored visit")
			break
		}
		expect(status == .Out_Of_Memory && visits == 0, "fault status")
		faults += 1
	}
	expect(faults > 0, "no allocation fault was exercised")
	fmt.println("event validation provider consumer ok")
}
