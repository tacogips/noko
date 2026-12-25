#+build darwin
package root_result_native

// Native checks of the explicit root result export against private stores
// prepared by prepare.py. RR_FIXTURE names the directory holding manifest.txt.
// Lines are `case NAME ID STORE EXPECTED_FILE` or `swap NAME FROM TO`. Every
// case that mutates its store has its own copy. A missing fixture fails.
// Captured bytes are never printed.

import "base:runtime"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import runhost "../../../odin/runhost"

Fixture_Case :: struct {
	id:       u64,
	store:    string,
	expected: []u8,
}

Fixture :: struct {
	cases: map[string]Fixture_Case,
	swaps: map[string][2]string,
}

load_fixture :: proc(t: ^testing.T) -> (f: Fixture, ok: bool) {
	dir := os.get_env("RR_FIXTURE", context.allocator)
	defer delete(dir)
	if !testing.expect(t, len(dir) > 0, "RR_FIXTURE is required") {return}
	path := strings.concatenate({dir, "/manifest.txt"})
	defer delete(path)
	data, err := os.read_entire_file(path, context.allocator)
	if !testing.expectf(t, err == nil, "read manifest %v", err) {return}
	defer delete(data)
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		parts := strings.split(line, " ", context.temp_allocator)
		if len(parts) == 5 && parts[0] == "case" {
			id: u64
			for ch in transmute([]u8)parts[2] {id = id * 10 + u64(ch - '0')}
			expected, rerr := os.read_entire_file(parts[4], context.allocator)
			if !testing.expectf(t, rerr == nil, "read expected %s", parts[1]) {return}
			f.cases[strings.clone(parts[1])] = {id = id, store = strings.clone(parts[3]), expected = expected}
		} else if len(parts) == 4 && parts[0] == "swap" {
			f.swaps[strings.clone(parts[1])] = {strings.clone(parts[2]), strings.clone(parts[3])}
		}
	}
	return f, len(f.cases) >= 6
}

free_fixture :: proc(f: ^Fixture) {
	for k, v in f.cases {
		delete(k)
		delete(v.store)
		delete(v.expected)
	}
	for k, v in f.swaps {
		delete(k)
		delete(v[0])
		delete(v[1])
	}
	delete(f.cases)
	delete(f.swaps)
}

Capture :: struct {
	calls: int,
	data:  [dynamic]u8,
	fail:  bool,
}

capture_write :: proc(ctx: rawptr, data: []u8) -> bool {
	c := (^Capture)(ctx)
	c.calls += 1
	if c.fail {return false}
	append(&c.data, ..data)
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
	for name in ([]string{"literal", "agent", "join"}) {
		c, found := f.cases[name]
		if !testing.expectf(t, found, "fixture case %s", name) {continue}
		for _ in 0 ..< 2 {
			w := Capture{}
			defer delete(w.data)
			out := export(c.store, c.id, &w, context.allocator)
			testing.expectf(t, out == .Written && w.calls == 1, "%s: outcome %v calls %d", name, out, w.calls)
			testing.expectf(t, string(w.data[:]) == string(c.expected), "%s: exported bytes differ", name)
		}
	}
	join := f.cases["join"]
	testing.expect(t, len(join.expected) > 4096)
}

@(test)
failed_and_unknown_sessions_write_nothing :: proc(t: ^testing.T) {
	f, ok := load_fixture(t)
	defer free_fixture(&f)
	if !ok {return}
	c, found := f.cases["failed"]
	if !testing.expect(t, found, "fixture case failed") {return}
	w := Capture{}
	defer delete(w.data)
	testing.expect(t, export(c.store, c.id, &w, context.allocator) == .Unavailable && w.calls == 0)
	lit := f.cases["literal"]
	testing.expect(t, export(lit.store, lit.id + 1000, &w, context.allocator) == .Unavailable && w.calls == 0)
	testing.expect(t, export(lit.store, 0, &w, context.allocator) == .Unavailable && w.calls == 0)
	testing.expect(t, w.calls == 0 && len(w.data) == 0)
}

@(test)
write_failure_is_reported_after_one_call :: proc(t: ^testing.T) {
	f, ok := load_fixture(t)
	defer free_fixture(&f)
	if !ok {return}
	c := f.cases["literal"]
	w := Capture{fail = true}
	defer delete(w.data)
	testing.expect(t, export(c.store, c.id, &w, context.allocator) == .Write_Failed && w.calls == 1)
}

Swap :: struct {
	from, to: cstring,
	calls:    int,
	renamed:  bool,
}

do_swap :: proc(ctx: rawptr) {
	s := (^Swap)(ctx)
	s.calls += 1
	s.renamed = posix.rename(s.from, s.to) == 0
}

late_swap_case :: proc(t: ^testing.T, f: ^Fixture, name: string) {
	c, found := f.cases[name]
	swap, has := f.swaps[name]
	if !testing.expectf(t, found && has, "fixture swap %s", name) {return}
	from := strings.clone_to_cstring(swap[0])
	to := strings.clone_to_cstring(swap[1])
	defer delete(from)
	defer delete(to)
	s := Swap{from = from, to = to}
	runhost.root_result_after_stage = do_swap
	runhost.root_result_after_stage_ctx = &s
	defer {
		runhost.root_result_after_stage = nil
		runhost.root_result_after_stage_ctx = nil
	}
	w := Capture{}
	defer delete(w.data)
	out := export(c.store, c.id, &w, context.allocator)
	testing.expectf(t, out == .Unavailable && w.calls == 0 && len(w.data) == 0, "%s: late replacement must write no byte", name)
	testing.expectf(t, s.calls == 1 && s.renamed, "%s: the replacement did not happen", name)
}

// Equal bytes under another inode are another file.
@(test)
late_identical_source_replacement_denies :: proc(t: ^testing.T) {
	f, ok := load_fixture(t)
	defer free_fixture(&f)
	if !ok {return}
	swap, has := f.swaps["swap_source_same"]
	if !testing.expect(t, has, "fixture swap swap_source_same") {return}
	before, before_err := os.read_entire_file(swap[1], context.allocator)
	defer delete(before)
	next, next_err := os.read_entire_file(swap[0], context.allocator)
	defer delete(next)
	testing.expect(t, before_err == nil && next_err == nil && string(before) == string(next), "the replacement differs")
	from := strings.clone_to_cstring(swap[0])
	to := strings.clone_to_cstring(swap[1])
	defer delete(from)
	defer delete(to)
	old, new_file, landed: posix.stat_t
	if !testing.expect(t, posix.stat(to, &old) == .OK && posix.stat(from, &new_file) == .OK) {return}
	testing.expect(t, old.st_ino != new_file.st_ino, "one inode")
	late_swap_case(t, &f, "swap_source_same")
	testing.expect(t, posix.stat(to, &landed) == .OK && landed.st_ino == new_file.st_ino)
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
	c := f.cases["agent"]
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
