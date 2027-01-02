#+build darwin
#+test
package root_result_native

// Checks that watch one export through its own hooks. The observed entry exists
// in test builds only, so these stay apart from the ordinary consumer.

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import runhost "../../../odin/runhost"

export_observed :: proc(store: string, id: u64, hooks: runhost.Result_Hooks, w: ^Capture, a: mem.Allocator) -> runhost.Result_Outcome {
	return runhost.root_result_export_observed(store, id, hooks, capture_write, w, a)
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
	// lifetime: the hooks point at this frame's locals, used only during a call.
	seen := Live_Pins{probe = &probe}
	hooks := runhost.Result_Hooks{after_stage = see_live_pins, ctx = &seen, probe = &probe}
	for name, i in ([]string{"literal", "agent", "agents"}) {
		c, found := fixture_case(t, &f, name)
		if !found {continue}
		probe = {reads = -1}
		seen.live = -1
		w := Capture{}
		defer delete(w.data)
		out := export_observed(c.store, c.id, hooks, &w, context.allocator)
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
	w := Capture{}
	defer delete(w.data)
	out := export_observed(c.store, c.id, {probe = &probe}, &w, context.allocator)
	testing.expectf(t, out == .Unavailable && w.calls == 0 && len(w.data) == 0, "outcome %v calls %d", out, w.calls)
	testing.expectf(t, probe.pinned == 1 && probe.peak == 1 && probe.released == 1, "pins %d peak %d released %d", probe.pinned, probe.peak, probe.released)
}

// A second export, run at the first one's barrier.
Nested :: struct {
	store:                    string,
	id:                       u64,
	probe:                    runhost.Result_Probe,
	capture:                  Capture,
	outcome:                  runhost.Result_Outcome,
	barriers, inner_barriers: int,
}

inner_barrier :: proc(ctx: rawptr) {
	(^Nested)(ctx).inner_barriers += 1
}

run_nested :: proc(ctx: rawptr) {
	n := (^Nested)(ctx)
	n.barriers += 1
	if n.barriers != 1 {return}
	n.outcome = export_observed(n.store, n.id, {after_stage = inner_barrier, ctx = n, probe = &n.probe}, &n.capture, context.allocator)
}

// Each export keeps its own seams: the inner one is refused its second pin and
// the outer one, held at its barrier meanwhile, keeps both pins and succeeds.
@(test)
a_nested_export_keeps_its_own_hooks :: proc(t: ^testing.T) {
	f, ok := load_fixture(t)
	defer free_fixture(&f)
	if !ok {return}
	c, found := fixture_case(t, &f, "agents")
	if !found {return}
	outer: runhost.Result_Probe
	// lifetime: both exports return before these locals end.
	nested := Nested{store = c.store, id = c.id, probe = {deny_at = 2}}
	defer delete(nested.capture.data)
	w := Capture{}
	defer delete(w.data)
	out := export_observed(c.store, c.id, {after_stage = run_nested, ctx = &nested, probe = &outer}, &w, context.allocator)
	testing.expectf(t, out == .Written && w.calls == 1 && string(w.data[:]) == string(c.expected), "outer: %v calls %d", out, w.calls)
	testing.expectf(t, nested.outcome == .Unavailable && nested.capture.calls == 0, "inner: %v calls %d", nested.outcome, nested.capture.calls)
	testing.expectf(t, nested.barriers == 1 && nested.inner_barriers == 0, "barriers %d, inner %d", nested.barriers, nested.inner_barriers)
	testing.expectf(t, outer.reads == 4 && outer.pinned == 2 && outer.peak == 2 && outer.released == 2, "outer: %v", outer)
	p := nested.probe
	testing.expectf(t, p.reads == 2 && p.pinned == 1 && p.peak == 1 && p.released == 1, "inner: %v", p)
}

Swap :: struct {
	from, to: cstring,
	calls:    int,
	renamed:  bool,
	live:     int, // result pins held at the moment of the replacement
	probe:    ^runhost.Result_Probe, // lifetime: the case's local
}

do_swap :: proc(ctx: rawptr) {
	s := (^Swap)(ctx)
	s.calls += 1
	if p := s.probe; p != nil {s.live = p.pinned - p.released}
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
	probe: runhost.Result_Probe
	// lifetime: the hooks point at this frame's locals, used only during the call.
	s := Swap{from = from, to = to, probe = &probe}
	w := Capture{}
	defer delete(w.data)
	out := export_observed(c.store, c.id, {after_stage = do_swap, ctx = &s, probe = &probe}, &w, context.allocator)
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
