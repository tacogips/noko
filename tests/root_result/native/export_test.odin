#+build darwin
package root_result_native

// Native checks of the explicit root result export against private stores
// prepared by prepare.py. RR_FIXTURE names the directory holding manifest.txt.
// Lines are `case NAME ID STORE EXPECTED_FILE` or `swap NAME FROM TO`, with
// paths relative to RR_FIXTURE. Exactly the cases and swaps below must be there.
// Every case that mutates its store has its own copy. A missing fixture fails.
// Captured bytes are never printed.

import "base:runtime"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import runhost "../../../odin/runhost"

CASE_COUNT :: 13
SWAP_COUNT :: 7

// The inventory of prepare.py.
@(rodata)
case_names := [CASE_COUNT]string{"literal", "pass", "agent", "join", "failed", "swap_receipt", "swap_source", "swap_blob", "swap_binding", "swap_journal", "swap_source_same", "agents", "swap_result_same"}
@(rodata)
case_ids := [CASE_COUNT]u64{11, 12, 13, 14, 15, 21, 22, 23, 24, 25, 26, 16, 27}
@(rodata)
swap_names := [SWAP_COUNT]string{"swap_receipt", "swap_source", "swap_blob", "swap_binding", "swap_journal", "swap_source_same", "swap_result_same"}

// Fields of one manifest, each a view of its text, in inventory order.
Manifest :: struct {
	stores, expected: [CASE_COUNT]string,
	from, to:         [SWAP_COUNT]string,
}

name_index :: proc(names: []string, name: string) -> int {
	for n, i in names {
		if n == name {return i}
	}
	return -1
}

// A path below the fixture directory, without a parent component.
relative_ok :: proc(path: string) -> bool {
	return len(path) > 0 && path[0] != '/' && !strings.contains(path, "..")
}

// Every line is complete and ends in a newline; every case and swap of the
// inventory appears exactly once with its own id. It allocates nothing.
parse_manifest :: proc(text: string) -> (m: Manifest, ok: bool) {
	if len(text) == 0 || text[len(text) - 1] != '\n' {return {}, false}
	found: Manifest
	rest := text
	for len(rest) > 0 {
		end := strings.index_byte(rest, '\n')
		line := rest[:end]
		rest = rest[end + 1:]
		parts: [6]string
		n := 0
		for {
			space := strings.index_byte(line, ' ')
			if n >= len(parts) {return {}, false}
			parts[n] = line if space < 0 else line[:space]
			if len(parts[n]) == 0 {return {}, false}
			n += 1
			if space < 0 {break}
			line = line[space + 1:]
		}
		switch {
		case n == 5 && parts[0] == "case":
			i := name_index(case_names[:], parts[1])
			if i < 0 || found.stores[i] != "" {return {}, false}
			id: u64
			if len(parts[2]) > 4 || parts[2][0] == '0' {return {}, false}
			for ch in transmute([]u8)parts[2] {
				if ch < '0' || ch > '9' {return {}, false}
				id = id * 10 + u64(ch - '0')
			}
			if id != case_ids[i] || !relative_ok(parts[3]) || !relative_ok(parts[4]) {return {}, false}
			found.stores[i], found.expected[i] = parts[3], parts[4]
		case n == 4 && parts[0] == "swap":
			i := name_index(swap_names[:], parts[1])
			if i < 0 || found.from[i] != "" || !relative_ok(parts[2]) || !relative_ok(parts[3]) {return {}, false}
			found.from[i], found.to[i] = parts[2], parts[3]
		case:
			return {}, false
		}
	}
	for s in found.stores {
		if s == "" {return {}, false}
	}
	for s in found.from {
		if s == "" {return {}, false}
	}
	return found, true
}

Fixture_Case :: struct {
	id:       u64,
	store:    string,
	expected: []u8,
}

// Owns every string and slice, all from `allocator`.
Fixture :: struct {
	allocator: mem.Allocator,
	cases:     [CASE_COUNT]Fixture_Case,
	swaps:     [SWAP_COUNT][2]string,
}

free_fixture :: proc(f: ^Fixture) {
	for v in f.cases {
		delete(v.store, f.allocator)
		delete(v.expected, f.allocator)
	}
	for v in f.swaps {
		delete(v[0], f.allocator)
		delete(v[1], f.allocator)
	}
	f^ = {}
}

fixture_path :: proc(dir, relative: string, a: mem.Allocator) -> (string, bool) {
	path, err := strings.concatenate({dir, "/", relative}, a)
	return path, err == nil
}

// The whole fixture or nothing: a refused row releases the earlier ones.
build_fixture :: proc(dir: string, a: mem.Allocator) -> (out: Fixture, ok: bool) {
	path, path_ok := fixture_path(dir, "manifest.txt", a)
	if !path_ok {return}
	defer delete(path, a)
	data, err := os.read_entire_file(path, a)
	if err != nil {return}
	defer delete(data, a)
	m, parsed := parse_manifest(string(data))
	if !parsed {return}
	f := Fixture{allocator = a}
	complete := false
	defer if !complete {free_fixture(&f)}
	for i in 0 ..< CASE_COUNT {
		f.cases[i].id = case_ids[i]
		store, store_ok := fixture_path(dir, m.stores[i], a)
		if !store_ok {return}
		f.cases[i].store = store
		file, file_ok := fixture_path(dir, m.expected[i], a)
		if !file_ok {return}
		expected, rerr := os.read_entire_file(file, a)
		delete(file, a)
		if rerr != nil {return}
		f.cases[i].expected = expected
	}
	for i in 0 ..< SWAP_COUNT {
		for relative, side in ([]string{m.from[i], m.to[i]}) {
			full, full_ok := fixture_path(dir, relative, a)
			if !full_ok {return}
			f.swaps[i][side] = full
		}
	}
	complete = true
	return f, true
}

load_fixture :: proc(t: ^testing.T) -> (f: Fixture, ok: bool) {
	dir := os.get_env("RR_FIXTURE", context.allocator)
	defer delete(dir)
	if !testing.expect(t, len(dir) > 0, "RR_FIXTURE is required") {return}
	f, ok = build_fixture(dir, context.allocator)
	testing.expect(t, ok, "the fixture is incomplete or unreadable")
	return
}

fixture_case :: proc(t: ^testing.T, f: ^Fixture, name: string) -> (Fixture_Case, bool) {
	i := name_index(case_names[:], name)
	if !testing.expectf(t, i >= 0, "fixture case %s", name) {return {}, false}
	return f.cases[i], true
}

fixture_swap :: proc(t: ^testing.T, f: ^Fixture, name: string) -> ([2]string, bool) {
	i := name_index(swap_names[:], name)
	if !testing.expectf(t, i >= 0, "fixture swap %s", name) {return {}, false}
	return f.swaps[i], true
}

// One line per case and swap, `skip` leaving one line out.
good_manifest :: proc(b: ^strings.Builder, skip := -1) -> string {
	strings.builder_reset(b)
	line := 0
	for name, i in case_names {
		if line != skip {
			strings.write_string(b, "case ")
			strings.write_string(b, name)
			strings.write_byte(b, ' ')
			strings.write_u64(b, case_ids[i])
			strings.write_string(b, " stores/s expected/e\n")
		}
		line += 1
	}
	for name in swap_names {
		if line != skip {
			strings.write_string(b, "swap ")
			strings.write_string(b, name)
			strings.write_string(b, " stores/a stores/b\n")
		}
		line += 1
	}
	return strings.to_string(b^)
}

@(test)
a_manifest_is_complete_or_refused :: proc(t: ^testing.T) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	_, ok := parse_manifest(good_manifest(&b))
	testing.expect(t, ok, "the good manifest is read")
	for skip in 0 ..< CASE_COUNT + SWAP_COUNT {
		_, missing := parse_manifest(good_manifest(&b, skip))
		testing.expectf(t, !missing, "line %d missing", skip)
	}
	whole := good_manifest(&b)
	_, cut := parse_manifest(whole[:len(whole) - 1])
	testing.expect(t, !cut, "a truncated manifest")
	for extra in ([]string{
		"case literal 11 stores/s expected/e\n",
		"swap swap_blob stores/a stores/b\n",
		"case other 99 stores/s expected/e\n",
		"swap other stores/a stores/b\n",
		"noise\n",
		"\n",
	}) {
		text := strings.concatenate({whole, extra})
		defer delete(text)
		_, accepted := parse_manifest(text)
		testing.expectf(t, !accepted, "extra line %q", extra)
	}
	// The first line is replaced by a broken one.
	tail := good_manifest(&b, 0)
	for first in ([]string{
		"case literal 1x stores/s expected/e\n",
		"case literal 011 stores/s expected/e\n",
		"case literal 12 stores/s expected/e\n",
		"case literal 11 /abs/s expected/e\n",
		"case literal 11 stores/../s expected/e\n",
		"case literal 11 stores/s\n",
		"case literal 11 stores/a b expected/e\n",
		"case literal  11 stores/s expected/e\n",
	}) {
		text := strings.concatenate({first, tail})
		defer delete(text)
		_, accepted := parse_manifest(text)
		testing.expectf(t, !accepted, "row %q", first)
	}
}

@(test)
a_refused_fixture_releases_its_rows :: proc(t: ^testing.T) {
	dir := os.get_env("RR_FIXTURE", context.allocator)
	defer delete(dir)
	if !testing.expect(t, len(dir) > 0, "RR_FIXTURE is required") {return}
	succeeded := false
	for n in 1 ..= 256 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, runtime.heap_allocator())
		fail := Failing{backing = mem.tracking_allocator(&track), fail_at = n}
		f, ok := build_fixture(dir, mem.Allocator{procedure = failing_proc, data = &fail})
		if ok {
			succeeded = true
			free_fixture(&f)
		}
		leaked, bad := len(track.allocation_map), len(track.bad_free_array)
		mem.tracking_allocator_destroy(&track)
		testing.expectf(t, leaked == 0 && bad == 0, "allocation %d leaked %d bad %d", n, leaked, bad)
		if succeeded {break}
	}
	testing.expect(t, succeeded, "the fixture loads once every allocation passes")
}

// `data` grows with its own allocator, never with the export's, so the export
// fault sweep cannot fail a capture.
Capture :: struct {
	calls: int,
	data:  [dynamic]u8,
	fail:  bool,
}

// Takes the whole slice or nothing: a refused growth keeps the earlier bytes.
capture_write :: proc(ctx: rawptr, data: []u8) -> bool {
	c := (^Capture)(ctx)
	c.calls += 1
	if c.fail {return false}
	before := len(c.data)
	if reserve(&c.data, before + len(data)) != nil {return false}
	added, err := append(&c.data, ..data)
	if err != nil || added != len(data) {
		resize(&c.data, before)
		return false
	}
	return true
}

// Fails the Nth allocation and passes every later one through.
Failing :: struct {
	backing: mem.Allocator,
	count:   int,
	fail_at: int,
}

failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.count == f.fail_at {return nil, .Out_Of_Memory}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

export :: proc(store: string, id: u64, w: ^Capture, a: mem.Allocator) -> runhost.Result_Outcome {
	return runhost.root_result_export(store, id, capture_write, w, a)
}

@(test)
exports_exact_bytes_for_each_kind :: proc(t: ^testing.T) {
	f, ok := load_fixture(t)
	defer free_fixture(&f)
	if !ok {return}
	for name in ([]string{"literal", "agent", "join", "agents"}) {
		c, found := fixture_case(t, &f, name)
		if !found {continue}
		for _ in 0 ..< 2 {
			w := Capture{}
			defer delete(w.data)
			out := export(c.store, c.id, &w, context.allocator)
			testing.expectf(t, out == .Written && w.calls == 1, "%s: outcome %v calls %d", name, out, w.calls)
			testing.expectf(t, string(w.data[:]) == string(c.expected), "%s: exported bytes differ", name)
		}
	}
	join, has_join := fixture_case(t, &f, "join")
	testing.expect(t, has_join && len(join.expected) > 4096)
}

// The result pins alive when staging ends.
Live_Pins :: struct {
	probe: ^runhost.Result_Probe,
	live:  int,
}

see_live_pins :: proc(ctx: rawptr) {
	v := (^Live_Pins)(ctx)
	v.live = v.probe.pinned - v.probe.released
}

// Each result file is read by the first and the final replay only. The first
// read's descriptor stays open for the whole export and none outlives it.
@(test)
an_unchanged_result_is_read_twice :: proc(t: ^testing.T) {
	f, ok := load_fixture(t)
	defer free_fixture(&f)
	if !ok {return}
	probe: runhost.Result_Probe
	// lifetime: the probe is this frame's local and the defer clears the seam.
	runhost.root_result_probe = &probe
	seen := Live_Pins{probe = &probe}
	runhost.root_result_after_stage = see_live_pins
	runhost.root_result_after_stage_ctx = &seen
	defer {
		runhost.root_result_probe = nil
		runhost.root_result_after_stage = nil
		runhost.root_result_after_stage_ctx = nil
	}
	for name, i in ([]string{"literal", "agent", "agents"}) {
		c, found := fixture_case(t, &f, name)
		if !found {continue}
		probe = {reads = -1}
		seen.live = -1
		w := Capture{}
		defer delete(w.data)
		out := export(c.store, c.id, &w, context.allocator)
		testing.expectf(t, out == .Written && string(w.data[:]) == string(c.expected), "%s: outcome %v", name, out)
		testing.expectf(t, probe.reads == 2 * i, "%s: %d result reads", name, probe.reads)
		testing.expectf(t, seen.live == i, "%s: %d pins alive at staging", name, seen.live)
		testing.expectf(t, probe.pinned == i && probe.peak == i && probe.released == i, "%s: pins %d peak %d released %d", name, probe.pinned, probe.peak, probe.released)
	}
}

// A descriptor refused for the second result, after the first is pinned, writes
// nothing and releases the live pin.
@(test)
a_refused_result_pin_releases_the_live_one :: proc(t: ^testing.T) {
	f, ok := load_fixture(t)
	defer free_fixture(&f)
	if !ok {return}
	c, found := fixture_case(t, &f, "agents")
	if !found {return}
	probe := runhost.Result_Probe{deny_at = 2}
	// lifetime: the probe is this frame's local and the defer clears the seam.
	runhost.root_result_probe = &probe
	defer runhost.root_result_probe = nil
	w := Capture{}
	defer delete(w.data)
	out := export(c.store, c.id, &w, context.allocator)
	testing.expectf(t, out == .Unavailable && w.calls == 0 && len(w.data) == 0, "outcome %v calls %d", out, w.calls)
	testing.expectf(t, probe.pinned == 1 && probe.peak == 1 && probe.released == 1, "pins %d peak %d released %d", probe.pinned, probe.peak, probe.released)
}

@(test)
failed_and_unknown_sessions_write_nothing :: proc(t: ^testing.T) {
	f, ok := load_fixture(t)
	defer free_fixture(&f)
	if !ok {return}
	c, found := fixture_case(t, &f, "failed")
	lit, has_lit := fixture_case(t, &f, "literal")
	if !found || !has_lit {return}
	w := Capture{}
	defer delete(w.data)
	testing.expect(t, export(c.store, c.id, &w, context.allocator) == .Unavailable && w.calls == 0)
	testing.expect(t, export(lit.store, lit.id + 1000, &w, context.allocator) == .Unavailable && w.calls == 0)
	testing.expect(t, export(lit.store, 0, &w, context.allocator) == .Unavailable && w.calls == 0)
	testing.expect(t, w.calls == 0 && len(w.data) == 0)
}

@(test)
write_failure_is_reported_after_one_call :: proc(t: ^testing.T) {
	f, ok := load_fixture(t)
	defer free_fixture(&f)
	if !ok {return}
	c, found := fixture_case(t, &f, "literal")
	if !found {return}
	w := Capture{fail = true}
	defer delete(w.data)
	testing.expect(t, export(c.store, c.id, &w, context.allocator) == .Write_Failed && w.calls == 1)
}

// The capture cannot grow, empty or already holding bytes: the export reports
// the failed write and the earlier bytes stay as they were.
@(test)
a_refused_capture_growth_fails_the_write :: proc(t: ^testing.T) {
	f, ok := load_fixture(t)
	defer free_fixture(&f)
	if !ok {return}
	c, found := fixture_case(t, &f, "literal")
	if !found || !testing.expect(t, len(c.expected) > 0) {return}
	for prior in ([]string{"", "kept"}) {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, runtime.heap_allocator())
		fail := Failing{backing = mem.tracking_allocator(&track)}
		w := Capture{}
		made: mem.Allocator_Error
		// Full to its capacity, so that any byte more needs growth.
		w.data, made = make([dynamic]u8, len(prior), len(prior), mem.Allocator{procedure = failing_proc, data = &fail})
		if testing.expect(t, made == nil) {
			copy(w.data[:], prior)
			fail.count, fail.fail_at = 0, 1
			out := export(c.store, c.id, &w, context.allocator)
			testing.expectf(t, out == .Write_Failed && w.calls == 1, "%q: outcome %v calls %d", prior, out, w.calls)
			testing.expectf(t, fail.count == 1, "%q: %d growth attempts", prior, fail.count)
			testing.expectf(t, string(w.data[:]) == prior, "%q: the capture changed", prior)
		}
		delete(w.data)
		leaked, bad := len(track.allocation_map), len(track.bad_free_array)
		mem.tracking_allocator_destroy(&track)
		testing.expectf(t, leaked == 0 && bad == 0, "%q: leaked %d bad %d", prior, leaked, bad)
	}
}

Swap :: struct {
	from, to: cstring,
	calls:    int,
	renamed:  bool,
	live:     int, // result pins held at the moment of the replacement
}

do_swap :: proc(ctx: rawptr) {
	s := (^Swap)(ctx)
	s.calls += 1
	if p := runhost.root_result_probe; p != nil {s.live = p.pinned - p.released}
	s.renamed = posix.rename(s.from, s.to) == 0
}

late_swap_case :: proc(t: ^testing.T, f: ^Fixture, name: string) {
	c, found := fixture_case(t, f, name)
	swap, has := fixture_swap(t, f, name)
	if !found || !has {return}
	from, from_err := strings.clone_to_cstring(swap[0])
	defer delete(from)
	to, to_err := strings.clone_to_cstring(swap[1])
	defer delete(to)
	if !testing.expect(t, from_err == nil && to_err == nil) {return}
	s := Swap{from = from, to = to}
	probe: runhost.Result_Probe
	// lifetime: both seams point at this frame's locals until the defer clears them.
	runhost.root_result_after_stage = do_swap
	runhost.root_result_after_stage_ctx = &s
	runhost.root_result_probe = &probe
	defer {
		runhost.root_result_after_stage = nil
		runhost.root_result_after_stage_ctx = nil
		runhost.root_result_probe = nil
	}
	w := Capture{}
	defer delete(w.data)
	out := export(c.store, c.id, &w, context.allocator)
	testing.expectf(t, out == .Unavailable && w.calls == 0 && len(w.data) == 0, "%s: late replacement must write no byte", name)
	testing.expectf(t, s.calls == 1 && s.renamed, "%s: the replacement did not happen", name)
	testing.expectf(t, s.live == probe.pinned && probe.released == probe.pinned, "%s: %d live at staging, %d pinned, %d released", name, s.live, probe.pinned, probe.released)
}

// Equal bytes under another inode are another file: the source and a result.
identical_replacement_case :: proc(t: ^testing.T, f: ^Fixture, name: string) {
	swap, has := fixture_swap(t, f, name)
	if !has {return}
	before, before_err := os.read_entire_file(swap[1], context.allocator)
	defer delete(before)
	next, next_err := os.read_entire_file(swap[0], context.allocator)
	defer delete(next)
	testing.expect(t, before_err == nil && next_err == nil && string(before) == string(next), "the replacement differs")
	from, from_err := strings.clone_to_cstring(swap[0])
	defer delete(from)
	to, to_err := strings.clone_to_cstring(swap[1])
	defer delete(to)
	if !testing.expect(t, from_err == nil && to_err == nil) {return}
	old, new_file, landed: posix.stat_t
	if !testing.expect(t, posix.stat(to, &old) == .OK && posix.stat(from, &new_file) == .OK) {return}
	testing.expect(t, old.st_ino != new_file.st_ino, "one inode")
	late_swap_case(t, f, name)
	testing.expect(t, posix.stat(to, &landed) == .OK && landed.st_ino == new_file.st_ino)
}

@(test)
late_identical_source_replacement_denies :: proc(t: ^testing.T) {
	f, ok := load_fixture(t)
	defer free_fixture(&f)
	if !ok {return}
	identical_replacement_case(t, &f, "swap_source_same")
}

@(test)
late_identical_result_replacement_denies :: proc(t: ^testing.T) {
	f, ok := load_fixture(t)
	defer free_fixture(&f)
	if !ok {return}
	identical_replacement_case(t, &f, "swap_result_same")
}

@(test)
late_binding_replacements_deny_without_partial_bytes :: proc(t: ^testing.T) {
	f, ok := load_fixture(t)
	defer free_fixture(&f)
	if !ok {return}
	for name in ([]string{"swap_receipt", "swap_source", "swap_blob", "swap_binding", "swap_journal"}) {
		late_swap_case(t, &f, name)
	}
}

@(test)
allocation_failure_denies_and_leaks_nothing :: proc(t: ^testing.T) {
	f, ok := load_fixture(t)
	defer free_fixture(&f)
	if !ok {return}
	c, found := fixture_case(t, &f, "agent")
	if !found {return}
	succeeded := false
	for n in 1 ..= 16 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, runtime.heap_allocator())
		fail := Failing{backing = mem.tracking_allocator(&track), fail_at = n}
		w := Capture{}
		out := export(c.store, c.id, &w, mem.Allocator{procedure = failing_proc, data = &fail})
		leaked := len(track.allocation_map)
		bad := len(track.bad_free_array)
		mem.tracking_allocator_destroy(&track)
		if out == .Written {
			succeeded = true
			testing.expect(t, string(w.data[:]) == string(c.expected))
		} else {
			testing.expectf(t, out == .Unavailable && w.calls == 0 && len(w.data) == 0, "allocation %d must deny", n)
		}
		testing.expectf(t, leaked == 0 && bad == 0, "allocation %d leaked %d bad %d", n, leaked, bad)
		delete(w.data)
		if succeeded {break}
	}
	testing.expect(t, succeeded, "export must succeed once every allocation passes")
}
