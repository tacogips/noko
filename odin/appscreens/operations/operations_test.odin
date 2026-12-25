#+test
#+build darwin
package operations_screen

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

import appmodel "../../appmodel"
import appshell "../../appshell"
import runhome "../../runhome"
import runs_screen "../runs"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import window "../../../vendor/emaki/odin/gekko/window"

@(private = "file")
Fake :: struct {
	text:   [Which]string, // lifetime: borrowed from the test
	state:  [Which]File_State,
	stamp:  [Which]u64,
	tails:  int,
}

@(private = "file")
fake_stamp :: proc(user: rawptr, home: string, which: Which) -> (Stamp, File_State) {
	f := (^Fake)(user)
	return {inode = u64(which), size = f.stamp[which]}, f.state[which]
}

@(private = "file")
fake_tail :: proc(user: rawptr, home: string, which: Which, buf: []u8) -> (int, bool, File_State) {
	f := (^Fake)(user)
	f.tails += 1
	if f.state[which] != .Read {return 0, false, f.state[which]}
	text := f.text[which]
	start := max(len(text) - len(buf), 0)
	return copy(buf, text[start:]), start == 0, .Read
}

@(private = "file")
fake_of :: proc(current: string) -> Fake {
	return {text = {.Current = current, .Rotated = ""}, state = {.Current = .Read, .Rotated = .Missing}}
}

@(private = "file")
opened :: proc(t: ^testing.T, f: ^Fake) -> ^Reader {
	r, ok := reader_open({user = f, stamp = fake_stamp, tail = fake_tail}, "/home", context.allocator)
	testing.expect(t, ok)
	return r
}

@(private = "file")
Read :: struct {
	status:  appmodel.Read_Status,
	data:    ^Data,
	problem: appmodel.Problem,
}

@(private = "file")
read :: proc(r: ^Reader, full := false) -> (out: Read) {
	draft := appmodel.Draft{allocator = context.temp_allocator}
	out.status = reader_read(r, full, nil, &draft, &out.problem)
	if out.status == .Published {out.data = (^Data)(draft.data)}
	return
}

// A line as appservice writes it; "" is a null detail.
@(private = "file")
line :: proc(name, event: string, detail := "") -> string {
	shown := "null"
	if detail != "" {shown = fmt.tprintf(`"%s"`, detail)}
	return fmt.tprintf(`{{"detail":%s,"event":"%s","name":"%s"}}` + "\n", shown, event, name)
}

@(test)
parse_valid :: proc(t: ^testing.T) {
	entry, ok := parse_line(`{"detail":null,"event":"started","name":"feed"}`)
	testing.expect(t, ok)
	testing.expect_value(t, text_of(&entry.name), "feed")
	testing.expect_value(t, text_of(&entry.event), "started")
	testing.expect_value(t, int(entry.detail.n), 0)
	entry, ok = parse_line(`{"detail":"exit-1","event":"restarted","name":"feed"}`)
	testing.expect(t, ok)
	testing.expect_value(t, text_of(&entry.detail), "exit-1")
}

@(test)
parse_refused :: proc(t: ^testing.T) {
	long := strings.repeat("a", 65, context.temp_allocator)
	cases := [?]string {
		`{"event":"started","detail":null,"name":"feed"}`,
		`{"detail": null,"event":"started","name":"feed"}`,
		`{"detail":null,"event":"Started","name":"feed"}`,
		fmt.tprintf(`{{"detail":null,"event":"%s","name":"feed"}}`, long),
		`{"detail":null,"event":"","name":"feed"}`,
		`{"detail":null,"event":"started","name":"feed"}x`,
		`{"detail":null,"event":"started","name":"feed"`,
		``,
	}
	for text in cases {
		_, ok := parse_line(text)
		testing.expectf(t, !ok, "accepted %q", text)
	}
	full := fmt.tprintf(`{{"detail":null,"event":"%s","name":"feed"}}`, strings.repeat("a", 64, context.temp_allocator))
	_, ok := parse_line(full)
	testing.expect(t, ok)
}

@(test)
tail_edges :: proc(t: ^testing.T) {
	// The torn last line is left out, a bad line is counted.
	text := strings.concatenate({line("a", "started"), "junk\n", line("b", "started"), `{"detail":null,"ev`}, context.temp_allocator)
	f := fake_of(text)
	r := opened(t, &f)
	defer reader_close(r)
	got := read(r)
	testing.expect_value(t, len(got.data.entries), 2)
	testing.expect_value(t, got.data.skipped, 1)
	testing.expect(t, !got.data.cut)
	if len(got.data.entries) == 2 {
		testing.expect_value(t, text_of(&got.data.entries[0].name), "b")
		testing.expect_value(t, text_of(&got.data.entries[1].name), "a")
	}
	// A tail that does not start the file loses its first piece.
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	// Lines of 227 bytes, so the tail starts inside a line and holds fewer than
	// MAX_ENTRIES of them: the first piece is reached and must be left out.
	wide := strings.repeat("a", 64, context.temp_allocator)
	one := line(wide, wide, wide)
	for strings.builder_len(b) <= MAX_TAIL {strings.write_string(&b, one)}
	big := fake_of(strings.to_string(b))
	other := opened(t, &big)
	defer reader_close(other)
	cut := read(other)
	testing.expect(t, cut.data.cut)
	testing.expect_value(t, cut.data.skipped, 0)
}

@(test)
rotated :: proc(t: ^testing.T) {
	old: strings.Builder
	strings.builder_init(&old, context.temp_allocator)
	one := line("old", "started")
	for _ in 0 ..< 600 {strings.write_string(&old, one)}
	f := fake_of(strings.concatenate({line("feed", "started"), line("feed", "stopped")}, context.temp_allocator))
	f.text[.Rotated], f.state[.Rotated] = strings.to_string(old), .Read
	r := opened(t, &f)
	defer reader_close(r)
	got := read(r)
	testing.expect_value(t, len(got.data.entries), MAX_ENTRIES)
	testing.expect(t, got.data.cut)
	testing.expect_value(t, text_of(&got.data.entries[0].event), "stopped")
	testing.expect_value(t, text_of(&got.data.entries[1].name), "feed")
	testing.expect_value(t, text_of(&got.data.entries[2].name), "old")
}

@(test)
services :: proc(t: ^testing.T) {
	f := fake_of(strings.concatenate({
		line("watch", "started"), line("feed", "restarted"), line("feed", "restarted"),
		line("feed", "aborted", "code"),
	}, context.temp_allocator))
	r := opened(t, &f)
	defer reader_close(r)
	got := read(r)
	testing.expect_value(t, len(got.data.services), 2)
	if len(got.data.services) == 2 {
		first, second := &got.data.services[0], &got.data.services[1]
		testing.expect_value(t, text_of(&first.last.name), "feed")
		testing.expect_value(t, text_of(&first.last.event), "aborted")
		testing.expect_value(t, first.restarts, 2)
		testing.expect_value(t, text_of(&second.last.name), "watch")
		testing.expect_value(t, second.restarts, 0)
	}
}

@(test)
reads_on_change :: proc(t: ^testing.T) {
	f := fake_of(line("feed", "started"))
	r := opened(t, &f)
	defer reader_close(r)
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Published)
	for _ in 0 ..< 3 {testing.expect_value(t, read(r).status, appmodel.Read_Status.Unchanged)}
	testing.expect_value(t, f.tails, 2) // current and rotated, once
	f.stamp[.Current] += 1
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Published)
	testing.expect_value(t, read(r, full = true).status, appmodel.Read_Status.Published)
	f.state[.Current] = .Refused
	got := read(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Failed)
	testing.expect_value(t, appmodel.problem_text(&got.problem), "The service log cannot be read.")
	none := Fake{state = {.Current = .Missing, .Rotated = .Missing}}
	empty := opened(t, &none)
	defer reader_close(empty)
	testing.expect(t, read(empty).data.absent)
}

// ---- the screen in a shell ---------------------------------------------------

@(private = "file")
Rig :: struct {
	hub: ^appmodel.Hub,
	sh:  ^appshell.Shell,
}

@(private = "file")
rig_open :: proc(t: ^testing.T, r: ^Rig) {
	hub, made := appmodel.hub_create({}, []appmodel.Source{runs_screen.SCREEN.source, SCREEN.source}, context.allocator)
	testing.expect(t, made)
	desk := appshell.Desk {
		pump = proc(user: rawptr, wait_ms: int) -> bool {return true},
		config = {title = "Noko", width = 1380, height = 840},
	}
	sh, ok := appshell.shell_create([]appshell.Screen{runs_screen.SCREEN, SCREEN}, hub, desk, context.allocator)
	testing.expect(t, ok)
	r.hub, r.sh = hub, sh
	appshell.shell_key(sh, {kind = .Down, key_code = window.KEY_2, modifiers = {.Command}})
}

@(private = "file")
rig_close :: proc(r: ^Rig) {
	appshell.shell_destroy(r.sh)
	appmodel.hub_destroy(r.hub)
}

// One run of each state, newest first.
@(private = "file")
publish_states :: proc(t: ^testing.T, r: ^Rig, total: int) {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	testing.expect(t, ok)
	data, made := appmodel.draft_new(&draft, runs_screen.Data)
	testing.expect(t, made)
	states := [?]runhome.State{.Running, .Waiting, .Nonterminal, .Completed, .Cancelled, .Failed, .Not_Recorded, .Unreadable}
	rows := make([]runs_screen.Row, len(states), draft.allocator)
	for &row, i in rows {
		row.number, row.state = u64(len(states) - i), states[i]
	}
	data^ = {rows = rows, total = total}
	appmodel.hub_publish(r.hub, 0, snapshot, draft)
}

@(private = "file")
publish_log :: proc(t: ^testing.T, r: ^Rig, reader: ^Reader) {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	testing.expect(t, ok)
	problem: appmodel.Problem
	testing.expect_value(t, reader_read(reader, false, nil, &draft, &problem), appmodel.Read_Status.Published)
	appmodel.hub_publish(r.hub, 1, snapshot, draft)
}

@(private = "file")
draw :: proc(t: ^testing.T, r: ^Rig) {
	_ = appshell.shell_turn({phase = .Live}, r.sh)
	pixels, err := appshell.shell_capture(r.sh, 1380, 840, 1)
	testing.expect_value(t, err, paint.Error.None)
	paint.release(&pixels)
}

@(private = "file")
drawn :: proc(r: ^Rig, text: string) -> bool {
	for label in r.sh.frame.labels[:r.sh.frame.label_count] {
		if label.text == text {return true}
	}
	return false
}

@(test)
counts :: proc(t: ^testing.T) {
	states := [?]runhome.State{.Running, .Waiting, .Nonterminal, .Completed, .Cancelled, .Failed, .Not_Recorded, .Unreadable}
	rows: [len(states)]runs_screen.Row
	for &row, i in rows {row.state = states[i]}
	data := runs_screen.Data{rows = rows[:]}
	got := tally(&data)
	testing.expect_value(t, got.active, 2)
	testing.expect_value(t, got.waiting, 1)
	testing.expect_value(t, got.failed, 1)
	testing.expect_value(t, got.completed, 1)
	testing.expect_value(t, got.count, 4)
	want := [?]u16{1, 2, 5, 7}
	for index, i in want {testing.expect_value(t, got.attention[i], index)}
}

@(test)
texts :: proc(t: ^testing.T) {
	r: Rig
	rig_open(t, &r)
	defer rig_close(&r)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Counting runs…"))
	publish_states(t, &r, 300)
	f := fake_of(strings.concatenate({line("feed", "restarted"), "junk\n"}, context.temp_allocator))
	reader := opened(t, &f)
	defer reader_close(reader)
	publish_log(t, &r, reader)
	draw(t, &r)
	want := [?]string {
		"In the newest 256 of 300 runs", "Needs attention", "noko session show 7", "Service log",
		"The log has no times. 1 line was skipped.", "1 restart",
	}
	for text in want {testing.expectf(t, drawn(&r, text), "not drawn: %s", text)}
	testing.expect(t, !drawn(&r, "No run needs attention."))

	other: Rig
	rig_open(t, &other)
	defer rig_close(&other)
	snapshot, draft, ok := appmodel.snapshot_begin(other.hub)
	testing.expect(t, ok)
	data, made := appmodel.draft_new(&draft, runs_screen.Data)
	testing.expect(t, made)
	data^ = {}
	appmodel.hub_publish(other.hub, 0, snapshot, draft)
	absent := Fake{state = {.Current = .Missing, .Rotated = .Missing}}
	empty := opened(t, &absent)
	defer reader_close(empty)
	publish_log(t, &other, empty)
	draw(t, &other)
	testing.expect(t, drawn(&other, "No run needs attention."))
	testing.expect(t, drawn(&other, "No service events yet."))
}

// Fails every allocation after the first `left` ones.
@(private = "file")
Short :: struct {
	backing: mem.Allocator,
	left:    int,
}

@(private = "file")
short_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Short)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if s.left == 0 {return nil, .Out_Of_Memory}
		s.left -= 1
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
open_fails_cleanly :: proc(t: ^testing.T) {
	f := fake_of("")
	opened_once := false
	for n in 0 ..< 8 {
		short := Short{backing = context.allocator, left = n}
		r, ok := reader_open({user = &f, stamp = fake_stamp, tail = fake_tail}, "/home", {procedure = short_proc, data = &short})
		if ok {
			reader_close(r)
			opened_once = true
			break
		}
		testing.expect(t, r == nil)
	}
	testing.expect(t, opened_once)
}
