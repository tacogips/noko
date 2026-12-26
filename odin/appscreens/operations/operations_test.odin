#+test
#+build darwin
package operations_screen

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

import appmodel "../../appmodel"
import appservice "../../appservice"
import appshell "../../appshell"
import runhome "../../runhome"
import runs_screen "../runs"
import logfixture "../../../tests/app_runs/logfixture"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import window "../../../vendor/emaki/odin/gekko/window"

@(private = "file")
Fake :: struct {
	text:     [Which]string, // lifetime: borrowed from the test
	state:    [Which]File_State,
	stamp:    [Which]u64,
	// Opens of a file that still find it replaced.
	replaced: [Which]int,
	aliased:  bool, // the rotated name gives the current file
	folders, opens, tails: int,
	held:     int, // descriptors not yet closed
	// By descriptor: the two files, then the folder.
	live:       [3]bool,
	closes:     [3]int,
	fail_close: [3]bool,
	bad_closes: int, // of a descriptor that was not open
	// Signalled by the next open of a file.
	stop_on_open: ^appservice.Signal,
}

@(private = "file")
FOLDER_AT :: 2

// The handle of a fake file is its place in Which; the folder is FOLDER_FD.
@(private = "file")
FOLDER_FD :: i32(100)

@(private = "file")
fake_folder :: proc(user: rawptr, home: string) -> (Log_Folder, File_State) {
	f := (^Fake)(user)
	f.folders += 1
	f.held += 1
	f.live[FOLDER_AT] = true
	return {fd = FOLDER_FD, device = 1}, .Read
}

@(private = "file")
fake_open :: proc(user: rawptr, folder: Log_Folder, which: Which) -> (i32, Stamp, File_State) {
	f := (^Fake)(user)
	f.opens += 1
	if f.stop_on_open != nil {appservice.signal_stop(f.stop_on_open)}
	if f.replaced[which] > 0 {
		f.replaced[which] -= 1
		return -1, {}, .Replaced
	}
	if f.state[which] != .Read {return -1, {}, f.state[which]}
	f.held += 1
	f.live[int(which)] = true
	seen := Which.Current if f.aliased else which
	return i32(which), {inode = u64(seen) + 1, size = u64(len(f.text[seen])), seconds = i64(f.stamp[seen])}, .Read
}

@(private = "file")
fake_tail :: proc(user: rawptr, fd: i32, size: u64, buf: []u8) -> (int, bool, File_State) {
	f := (^Fake)(user)
	f.tails += 1
	text := f.text[Which(fd)]
	start := max(len(text) - len(buf), 0)
	return copy(buf, text[start:]), start == 0, .Read
}

@(private = "file")
fake_close :: proc(user: rawptr, fd: i32) -> bool {
	f := (^Fake)(user)
	at := FOLDER_AT if fd == FOLDER_FD else int(fd)
	if at < 0 || at >= len(f.live) || !f.live[at] {
		f.bad_closes += 1
		return false
	}
	// The descriptor is gone also when the close fails.
	f.live[at] = false
	f.closes[at] += 1
	f.held -= 1
	return !f.fail_close[at]
}

@(private = "file")
store_of :: proc(f: ^Fake) -> Store {
	return {user = f, folder = fake_folder, open = fake_open, tail = fake_tail, close = fake_close}
}

@(private = "file")
fake_of :: proc(current: string) -> Fake {
	return {text = {.Current = current, .Rotated = ""}, state = {.Current = .Read, .Rotated = .Missing}}
}

@(private = "file")
opened :: proc(t: ^testing.T, f: ^Fake) -> (^Reader, bool) {
	r, ok := reader_open(store_of(f), "/home", context.allocator)
	return r, testing.expect(t, ok && r != nil)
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
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	got := read(r)
	if !testing.expect(t, got.data != nil && len(got.data.entries) == 2) {return}
	testing.expect_value(t, got.data.skipped, 1)
	testing.expect(t, !got.data.cut)
	testing.expect_value(t, text_of(&got.data.entries[0].name), "b")
	testing.expect_value(t, text_of(&got.data.entries[1].name), "a")
	// A tail that does not start the file loses its first piece.
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	// Lines of 227 bytes, so the tail starts inside a line and holds fewer than
	// MAX_ENTRIES of them: the first piece is reached and must be left out.
	wide := strings.repeat("a", 64, context.temp_allocator)
	one := line(wide, wide, wide)
	for strings.builder_len(b) <= MAX_TAIL {strings.write_string(&b, one)}
	big := fake_of(strings.to_string(b))
	other, opened_big := opened(t, &big)
	if !opened_big {return}
	defer reader_close(other)
	cut := read(other)
	if !testing.expect(t, cut.data != nil) {return}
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
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	got := read(r)
	if !testing.expect(t, got.data != nil && len(got.data.entries) == MAX_ENTRIES) {return}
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
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	got := read(r)
	if !testing.expect(t, got.data != nil) {return}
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
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Published)
	for _ in 0 ..< 3 {testing.expect_value(t, read(r).status, appmodel.Read_Status.Unchanged)}
	testing.expect_value(t, f.tails, 1) // the rotated file is missing
	f.stamp[.Current] += 1
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Published)
	testing.expect_value(t, read(r, full = true).status, appmodel.Read_Status.Published)
	f.state[.Current] = .Refused
	got := read(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Failed)
	testing.expect_value(t, appmodel.problem_text(&got.problem), "The service log cannot be read.")
	testing.expect_value(t, f.held, 0)
	none := Fake{state = {.Current = .Missing, .Rotated = .Missing}}
	empty, opened_empty := opened(t, &none)
	if !opened_empty {return}
	defer reader_close(empty)
	missing := read(empty)
	if !testing.expect(t, missing.data != nil) {return}
	testing.expect(t, missing.data.absent)
}

// One folder and at most one descriptor per file in an attempt, all closed.
@(test)
handles_per_poll :: proc(t: ^testing.T) {
	f := fake_of(line("feed", "started"))
	f.text[.Rotated], f.state[.Rotated] = line("feed", "stopped"), .Read
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Published)
	testing.expect_value(t, f.tails, 2) // a short current file needs both
	testing.expect_value(t, f.held, 0)
	f.folders, f.opens, f.tails = 0, 0, 0
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Unchanged)
	testing.expect_value(t, f.folders, 1)
	testing.expect_value(t, f.opens, 2)
	testing.expect_value(t, f.tails, 0)
	testing.expect_value(t, f.held, 0)

	// The second file is refused: the first one is closed.
	f.state[.Rotated] = .Refused
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Failed)
	testing.expect_value(t, f.held, 0)
	f.state[.Rotated] = .Failed
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Failed)
	testing.expect_value(t, f.held, 0)

	// Stopped before the first attempt: nothing is opened.
	stop: appservice.Signal
	appservice.signal_stop(&stop)
	f.folders = 0
	draft := appmodel.Draft{allocator = context.temp_allocator}
	problem: appmodel.Problem
	testing.expect_value(t, reader_read(r, true, &stop, &draft, &problem), appmodel.Read_Status.Unchanged)
	testing.expect_value(t, f.folders, 0)
	testing.expect_value(t, f.held, 0)
}

@(test)
rotation_retries :: proc(t: ^testing.T) {
	f := fake_of(line("feed", "started"))
	f.text[.Rotated], f.state[.Rotated] = line("feed", "stopped"), .Read
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Published)
	f.stamp[.Current] += 1
	f.text[.Current] = line("feed", "restarted")

	// .1 is replaced once between its open and its check: read again, fresh.
	f.replaced[.Rotated] = 1
	f.folders, f.tails = 0, 0
	got := read(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	testing.expect_value(t, f.folders, 2)
	testing.expect_value(t, f.tails, 2) // none for the replaced attempt
	testing.expect_value(t, f.held, 0)
	if !testing.expect(t, got.data != nil && len(got.data.entries) == 2) {return}
	testing.expect_value(t, text_of(&got.data.entries[0].event), "restarted")

	// Replaced on every attempt: quiet, bounded and nothing read.
	f.stamp[.Current] += 1
	f.replaced[.Current] = 100
	f.folders, f.tails = 0, 0
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Unchanged)
	testing.expect_value(t, f.folders, MAX_ATTEMPTS)
	testing.expect_value(t, f.tails, 0)
	testing.expect_value(t, f.held, 0)
	f.replaced[.Current] = 0
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Published)

	// Rotated between the two opens: one file under both names is not read twice.
	f.aliased = true
	f.folders, f.tails = 0, 0
	testing.expect_value(t, read(r, full = true).status, appmodel.Read_Status.Unchanged)
	testing.expect_value(t, f.folders, MAX_ATTEMPTS)
	testing.expect_value(t, f.tails, 0)
	testing.expect_value(t, f.held, 0)
}

@(private = "file")
RW :: posix.mode_t{.IRUSR, .IWUSR}

@(private = "file")
close_checked :: proc(t: ^testing.T, fd: posix.FD) {
	testing.expect(t, posix.close(fd) == .OK)
}

// The production open of a name that may not be read. One that is opened all the
// same is closed.
@(private = "file")
expect_open :: proc(t: ^testing.T, folder: Log_Folder, which: Which, want: File_State, loc := #caller_location) {
	fd, _, state := native_open(nil, folder, which)
	testing.expect_value(t, state, want, loc = loc)
	if state == .Read {testing.expect(t, native_close(nil, fd), loc = loc)}
}

// The checks of an opened file, on real files below TMPDIR.
@(test)
native_log_checks :: proc(t: ^testing.T) {
	files, made := logfixture.open_fixture()
	if !testing.expect(t, made, "a private TMPDIR is required") {return}
	defer testing.expect(t, logfixture.close_fixture(&files))
	if !testing.expect(t, logfixture.create(&files, .Log, RW)) {return}
	if !testing.expect(t, logfixture.create(&files, .Fresh, RW)) {return}
	fd := posix.openat(files.dir, logfixture.name_of(.Log), {.NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fd >= 0) {return}
	defer close_checked(t, fd)
	st: posix.stat_t
	if !testing.expect(t, posix.fstat(fd, &st) == .OK) {return}
	device := u64(st.st_dev)
	_, state := inspect_log(fd, device)
	testing.expect_value(t, state, File_State.Read)
	_, state = inspect_log(fd, device + 1)
	testing.expect_value(t, state, File_State.Refused)
	testing.expect_value(t, log_state(&st, device, posix.geteuid() + 1), File_State.Refused)

	// The production open follows no symbolic link and tells a missing file.
	folder := Log_Folder{fd = i32(files.dir), device = device}
	if !testing.expect(t, logfixture.symbolic_link(&files, .Log, .Supervisor)) {return}
	expect_open(t, folder, .Current, .Refused)
	expect_open(t, folder, .Rotated, .Missing)

	// A failed close overrides what was found, and is told by the store.
	testing.expect_value(t, closed_state(true, .Replaced), File_State.Replaced)
	for found in File_State {testing.expect_value(t, closed_state(false, found), File_State.Failed)}
	testing.expect(t, !native_close(nil, -1))

	// Two links are refused, not taken for a replacement.
	if !testing.expect(t, logfixture.hard_link(&files, .Log, .Second)) {return}
	_, state = inspect_log(fd, device)
	testing.expect_value(t, state, File_State.Refused)
	if !testing.expect(t, logfixture.drop(&files, .Second)) {return}

	// Another file put over the name while open: one without a link.
	if !testing.expect(t, logfixture.replace(&files, .Fresh, .Log)) {return}
	_, state = inspect_log(fd, device)
	testing.expect_value(t, state, File_State.Replaced)

	// The mode is checked before the links: a readable file without one is not
	// taken for a rotation.
	open_fd := posix.openat(files.dir, logfixture.name_of(.Log), {.NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, open_fd >= 0) {return}
	defer close_checked(t, open_fd)
	testing.expect(t, logfixture.set_mode(open_fd, {.IRUSR, .IWUSR, .IRGRP}))
	testing.expect(t, logfixture.drop(&files, .Log))
	_, state = inspect_log(open_fd, device)
	testing.expect_value(t, state, File_State.Refused)
}

// ---- the screen in a shell ---------------------------------------------------

@(private = "file")
Rig :: struct {
	hub:       ^appmodel.Hub,
	sh:        ^appshell.Shell,
	// Not zero: the snapshot this many publications from now is refused.
	refuse_in: int,
}

// False with nothing left to close.
@(private = "file")
rig_open :: proc(t: ^testing.T, r: ^Rig) -> bool {
	r^ = {}
	hub, made := appmodel.hub_create({}, []appmodel.Source{runs_screen.SCREEN.source, SCREEN.source}, context.allocator)
	if !testing.expect(t, made) {return false}
	desk := appshell.Desk {
		pump = proc(user: rawptr, wait_ms: int) -> bool {return true},
		config = {title = "Noko", width = 1380, height = 840},
	}
	sh, ok := appshell.shell_create([]appshell.Screen{runs_screen.SCREEN, SCREEN}, hub, desk, context.allocator)
	if !testing.expect(t, ok) {
		appmodel.hub_destroy(hub)
		return false
	}
	r^ = {hub = hub, sh = sh}
	appshell.shell_key(sh, {kind = .Down, key_code = window.KEY_2, modifiers = {.Command}})
	return true
}

@(private = "file")
rig_close :: proc(r: ^Rig) {
	appshell.shell_destroy(r.sh)
	appmodel.hub_destroy(r.hub)
}

@(private = "file")
turn :: proc(r: ^Rig) {
	_ = appshell.shell_turn({phase = .Live}, r.sh)
}

// The hub does not export the name of its snapshot type.
@(private = "file")
Snapshot_Handle :: type_of(appmodel.Model{}.current[0])

// False with nothing to release.
@(private = "file")
begin :: proc(r: ^Rig) -> (snapshot: Snapshot_Handle, draft: appmodel.Draft, ok: bool) {
	// lifetime: short outlives snapshot_begin, its only user.
	held := r.hub.allocator
	short := Short{backing = held, left = 0}
	if r.refuse_in > 0 {
		r.refuse_in -= 1
		if r.refuse_in == 0 {r.hub.allocator = {procedure = short_proc, data = &short}}
	}
	snapshot, draft, ok = appmodel.snapshot_begin(r.hub)
	r.hub.allocator = held
	return
}

// Runs rows made by hand, newest first, completed as a read of that section.
@(private = "file")
publish_rows :: proc(r: ^Rig, states: []runhome.State, total: int) -> bool {
	snapshot, draft, ok := begin(r)
	if !ok {return false}
	data, made := appmodel.draft_new(&draft, runs_screen.Data)
	if !made {
		appmodel.snapshot_free(snapshot, r.hub.allocator)
		return false
	}
	rows, err := make([]runs_screen.Row, len(states), draft.allocator)
	if err != nil || len(rows) != len(states) {
		appmodel.snapshot_free(snapshot, r.hub.allocator)
		return false
	}
	for &row, i in rows {
		row.number, row.state = u64(len(states) - i), states[i]
	}
	data^ = {rows = rows, total = total}
	appmodel.read_complete(r.hub, 0, snapshot, draft, .Published, {})
	turn(r)
	return true
}

// A read of the runs that published nothing: Failed with this text, or
// Unchanged.
@(private = "file")
runs_read :: proc(r: ^Rig, status: appmodel.Read_Status, text := "") -> bool {
	snapshot, draft, ok := begin(r)
	if !ok {return false}
	problem: appmodel.Problem
	appmodel.problem_set(&problem, text)
	appmodel.read_complete(r.hub, 0, snapshot, draft, status, problem)
	turn(r)
	return true
}

// One read of the log source, completed once as the worker completes it, and
// one turn of the main thread. ok is false with nothing read. allocations: what
// the draft may still make.
@(private = "file")
feed :: proc(r: ^Rig, reader: ^Reader, full := false, allocations := max(int)) -> (status: appmodel.Read_Status, ok: bool) {
	snapshot, draft, begun := begin(r)
	if !begun {return .Unchanged, false}
	// lifetime: short outlives the draft, which allocates through it.
	short := Short{backing = draft.allocator, left = allocations}
	draft.allocator = {procedure = short_proc, data = &short}
	problem: appmodel.Problem
	status = reader_read(reader, full, nil, &draft, &problem)
	appmodel.read_complete(r.hub, 1, snapshot, draft, status, problem)
	turn(r)
	return status, true
}

@(private = "file")
fed :: proc(t: ^testing.T, r: ^Rig, reader: ^Reader, want: appmodel.Read_Status, full := false, allocations := max(int), loc := #caller_location) -> bool {
	status, ok := feed(r, reader, full, allocations)
	if !testing.expect(t, ok, loc = loc) {return false}
	return testing.expect_value(t, status, want, loc = loc)
}

@(private = "file")
draw :: proc(t: ^testing.T, r: ^Rig) {
	turn(r)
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

@(private = "file")
state_of :: proc(r: ^Rig) -> ^Screen_State {
	return (^Screen_State)(r.sh.states[1])
}

@(private = "file")
ONE_OF_EACH := [?]runhome.State{.Running, .Waiting, .Nonterminal, .Completed, .Cancelled, .Failed, .Not_Recorded, .Unreadable}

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
	if !rig_open(t, &r) {return}
	defer rig_close(&r)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Counting runs…"))
	if !testing.expect(t, publish_rows(&r, ONE_OF_EACH[:], 300)) {return}
	f := fake_of(strings.concatenate({line("feed", "restarted"), "junk\n"}, context.temp_allocator))
	reader, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(reader)
	if !fed(t, &r, reader, .Published) {return}
	draw(t, &r)
	want := [?]string {
		"In the newest 256 of 300 runs", "Needs attention", "noko session show 7", "Service log",
		"The log has no times. 1 line was skipped.", "1 restart",
	}
	for text in want {testing.expectf(t, drawn(&r, text), "not drawn: %s", text)}
	testing.expect(t, !drawn(&r, "No run needs attention."))

	other: Rig
	if !rig_open(t, &other) {return}
	defer rig_close(&other)
	if !testing.expect(t, publish_rows(&other, {}, 0)) {return}
	absent := Fake{state = {.Current = .Missing, .Rotated = .Missing}}
	empty, opened_empty := opened(t, &absent)
	if !opened_empty {return}
	defer reader_close(empty)
	if !fed(t, &other, empty, .Published) {return}
	draw(t, &other)
	testing.expect(t, drawn(&other, "No run needs attention."))
	testing.expect(t, drawn(&other, "No service events yet."))
}

@(private = "file")
NO_MEMORY :: "Not enough memory."

// A refused snapshot reads and publishes nothing; a late refusal keeps the
// data; a later read that changes nothing clears the problem.
@(test)
failed_reads_are_told :: proc(t: ^testing.T) {
	f := fake_of(line("feed", "started"))
	reader, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(reader)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)
	health := &r.sh.model.health[1]

	r.refuse_in = 1
	_, begun := feed(&r, reader)
	testing.expect(t, !begun)
	testing.expect_value(t, f.folders, 0)
	testing.expect(t, r.hub.pending[1] == nil && r.sh.model.current[1] == nil)

	if !fed(t, &r, reader, .Published) {return}
	held := r.sh.model.current[1]
	if !testing.expect(t, held != nil) {return}
	revision := held.revision

	// The data and the entries are made, the services are refused.
	if !fed(t, &r, reader, .Failed, full = true, allocations = 2) {return}
	testing.expect(t, health.failed)
	testing.expect_value(t, appmodel.problem_text(&health.problem), NO_MEMORY)
	testing.expect(t, r.sh.model.current[1] == held && held.revision == revision)
	draw(t, &r)
	data, has := appmodel.model_data(&r.sh.model, ID, Data)
	if !testing.expect(t, has) {return}
	testing.expect_value(t, len(data.entries), 1)
	testing.expect(t, drawn(&r, NO_MEMORY) && drawn(&r, "started"))

	if !fed(t, &r, reader, .Unchanged) {return}
	draw(t, &r)
	testing.expect(t, !health.failed)
	testing.expect(t, r.sh.model.current[1] == held && held.revision == revision)
	testing.expect(t, !drawn(&r, NO_MEMORY) && drawn(&r, "started"))
}

@(private = "file")
UNREADABLE :: "The service log cannot be read."

// Every descriptor is closed once, whichever of them fails, and a failed close
// publishes nothing, keeps the marks and is not tried again.
@(test)
close_failures_are_told :: proc(t: ^testing.T) {
	f := fake_of(line("feed", "started"))
	f.text[.Rotated], f.state[.Rotated] = line("feed", "stopped"), .Read
	reader, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(reader)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)
	health := &r.sh.model.health[1]

	// The first read: nothing is published yet and nothing becomes marked.
	f.fail_close[FOLDER_AT] = true
	if !fed(t, &r, reader, .Failed) {return}
	testing.expect(t, !reader.published && r.sh.model.current[1] == nil)
	f.fail_close = {}
	if !fed(t, &r, reader, .Published) {return}

	for at in 0 ..< len(f.live) {
		held := r.sh.model.current[1]
		if !testing.expect(t, held != nil) {return}
		revision, marks := held.revision, reader.marks
		f.stamp[.Current] += 1
		f.text[.Current] = line("feed", "restarted")
		f.closes = {}
		f.fail_close[at] = true
		if !fed(t, &r, reader, .Failed) {return}
		testing.expect_value(t, f.closes, [3]int{1, 1, 1})
		testing.expect_value(t, f.held, 0)
		testing.expect(t, health.failed)
		testing.expect_value(t, appmodel.problem_text(&health.problem), UNREADABLE)
		testing.expect(t, reader.marks == marks)
		testing.expect(t, r.sh.model.current[1] == held && held.revision == revision)

		// The same changed stamps: a normal poll reads both short tails.
		f.fail_close = {}
		f.tails = 0
		if !fed(t, &r, reader, .Published) {return}
		testing.expect_value(t, f.tails, 2)
		testing.expect(t, !health.failed)
		data, has := appmodel.model_data(&r.sh.model, ID, Data)
		if !testing.expect(t, has && len(data.entries) == 2) {return}
		testing.expect_value(t, text_of(&data.entries[0].event), "restarted")
	}

	// A poll that finds nothing new tells the failure too.
	held := r.sh.model.current[1]
	marks := reader.marks
	f.tails, f.closes = 0, {}
	f.fail_close[0] = true
	if !fed(t, &r, reader, .Failed) {return}
	testing.expect_value(t, f.tails, 0)
	testing.expect_value(t, f.closes, [3]int{1, 1, 1})
	testing.expect(t, reader.marks == marks && r.sh.model.current[1] == held)

	// A replaced file is not tried again after a failed close: of the current
	// file, then of the folder.
	f.replaced[.Rotated] = 1
	f.folders, f.opens, f.closes = 0, 0, {}
	if !fed(t, &r, reader, .Failed) {return}
	testing.expect_value(t, f.folders, 1)
	testing.expect_value(t, f.opens, 2)
	testing.expect_value(t, f.closes, [3]int{1, 0, 1})
	f.fail_close = {}
	f.fail_close[FOLDER_AT] = true
	f.replaced[.Current] = 1
	f.folders, f.opens, f.closes = 0, 0, {}
	if !fed(t, &r, reader, .Failed) {return}
	testing.expect_value(t, f.folders, 1)
	testing.expect_value(t, f.opens, 1)
	testing.expect_value(t, f.closes, [3]int{0, 0, 1})

	// The second file is refused: the first one is closed, also in vain.
	f.fail_close = {}
	f.fail_close[0] = true
	f.state[.Rotated] = .Refused
	f.closes = {}
	if !fed(t, &r, reader, .Failed) {return}
	testing.expect_value(t, f.closes, [3]int{1, 0, 1})
	f.state[.Rotated] = .Read

	// Stopped between the opens and the tails.
	stop: appservice.Signal
	f.stop_on_open = &stop
	f.fail_close = {}
	f.fail_close[1] = true
	f.stamp[.Current] += 1
	f.tails, f.closes = 0, {}
	draft := appmodel.Draft{allocator = context.temp_allocator}
	problem: appmodel.Problem
	testing.expect_value(t, reader_read(reader, false, &stop, &draft, &problem), appmodel.Read_Status.Failed)
	testing.expect_value(t, appmodel.problem_text(&problem), UNREADABLE)
	testing.expect_value(t, f.tails, 0)
	testing.expect_value(t, f.closes, [3]int{1, 1, 1})
	testing.expect(t, reader.marks == marks)
	testing.expect_value(t, f.held, 0)
	testing.expect_value(t, f.bad_closes, 0)
}

@(private = "file")
NO_RUNS :: "Runs not counted. The runs folder cannot be read."
@(private = "file")
OLD_COUNTS :: "Counts may be out of date. The runs folder cannot be read."
@(private = "file")
RUNS_BROKEN :: "The runs folder cannot be read."

// The health of the Runs source, apart from the log's own.
@(test)
runs_failure_is_flagged :: proc(t: ^testing.T) {
	f := fake_of(line("feed", "started"))
	reader, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(reader)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)
	if !fed(t, &r, reader, .Published) {return}

	if !testing.expect(t, runs_read(&r, .Failed, RUNS_BROKEN)) {return}
	draw(t, &r)
	testing.expect(t, drawn(&r, NO_RUNS) && !drawn(&r, "Counting runs…"))

	if !testing.expect(t, publish_rows(&r, ONE_OF_EACH[:], len(ONE_OF_EACH))) {return}
	draw(t, &r)
	testing.expect(t, !drawn(&r, NO_RUNS) && !drawn(&r, OLD_COUNTS))
	revision := appmodel.model_revision(&r.sh.model, runs_screen.ID)

	// The log fails too: both are told, and the old rows stay.
	f.state[.Current] = .Refused
	if !fed(t, &r, reader, .Failed) {return}
	draw(t, &r)
	if !testing.expect(t, runs_read(&r, .Failed, RUNS_BROKEN)) {return}
	testing.expect(t, r.sh.dirty) // health alone redraws this screen
	draw(t, &r)
	testing.expect(t, drawn(&r, OLD_COUNTS) && drawn(&r, "noko session show 7"))
	testing.expect(t, drawn(&r, "The service log cannot be read."))

	if !testing.expect(t, runs_read(&r, .Unchanged)) {return}
	testing.expect(t, r.sh.dirty)
	draw(t, &r)
	testing.expect(t, !drawn(&r, OLD_COUNTS) && drawn(&r, "noko session show 7"))
	testing.expect(t, drawn(&r, "The service log cannot be read."))
	testing.expect_value(t, appmodel.model_revision(&r.sh.model, runs_screen.ID), revision)
}

// Rows numbered 256 down to 1; those of odd or even place wait.
@(private = "file")
half_waiting :: proc(odd: bool) -> (states: [256]runhome.State) {
	for &state, i in states {
		state = .Waiting if (i % 2 == 1) == odd else .Completed
	}
	return
}

@(private = "file")
scroll_attention :: proc(r: ^Rig, dy: f64) {
	appshell.shell_scroll(r.sh, {x = 400, y = 200, dy = dy, precise = true})
}

// One pass over 256 runs for each publication of them, whatever else happens.
@(test)
counts_once_per_publication :: proc(t: ^testing.T) {
	f := fake_of(line("feed", "started"))
	reader, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(reader)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)
	even, odd := half_waiting(false), half_waiting(true)
	if !testing.expect(t, publish_rows(&r, even[:], 256)) {return}
	s := state_of(&r)
	testing.expect_value(t, s.visits, 0)
	draw(t, &r)
	testing.expect_value(t, s.visits, 256)
	testing.expect(t, drawn(&r, "noko session show 256"))
	testing.expect_value(t, s.counted.count, 128)

	s.visits = 0
	scroll_attention(&r, -100_000)
	draw(t, &r)
	testing.expect(t, drawn(&r, "noko session show 2") && !drawn(&r, "noko session show 256"))
	if !fed(t, &r, reader, .Published) {return} // the log only
	draw(t, &r)
	if !testing.expect(t, runs_read(&r, .Failed, RUNS_BROKEN)) {return}
	draw(t, &r)
	if !testing.expect(t, runs_read(&r, .Unchanged)) {return}
	draw(t, &r)
	testing.expect_value(t, s.visits, 0)

	// Other rows: one pass, the last entry is another one and the offset holds.
	if !testing.expect(t, publish_rows(&r, odd[:], 256)) {return}
	draw(t, &r)
	testing.expect_value(t, s.visits, 256)
	testing.expect(t, drawn(&r, "noko session show 1") && !drawn(&r, "noko session show 2"))
	testing.expect_value(t, s.attention.offset, i64((128 * 36 - 180) * 64))
	s.visits = 0
	scroll_attention(&r, 100_000)
	draw(t, &r)
	testing.expect(t, drawn(&r, "noko session show 255"))
	testing.expect_value(t, s.attention.offset, i64(0))

	// No rows are counted once too.
	if !testing.expect(t, publish_rows(&r, {}, 0)) {return}
	draw(t, &r)
	draw(t, &r)
	testing.expect_value(t, s.visits, 0)
	testing.expect_value(t, s.counted.count, 0)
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
		r, ok := reader_open(store_of(&f), "/home", {procedure = short_proc, data = &short})
		if ok {
			reader_close(r)
			opened_once = true
			break
		}
		testing.expect(t, r == nil)
	}
	testing.expect(t, opened_once)
}

// The log published while another screen is shown is drawn on switching, and
// Runs data redraws this screen while it is shown.
@(test)
inactive_data_waits_for_switch :: proc(t: ^testing.T) {
	f := fake_of(line("feed", "restarted"))
	reader, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(reader)
	r: Rig
	if !rig_open(t, &r) {return}
	defer rig_close(&r)
	appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_1, modifiers = {.Command}})
	draw(t, &r)
	if !fed(t, &r, reader, .Published) {return}
	testing.expect(t, !r.sh.dirty)
	testing.expect(t, r.sh.model.current[1] != nil)
	appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_2, modifiers = {.Command}})
	testing.expect(t, r.sh.dirty)
	draw(t, &r)
	testing.expect(t, drawn(&r, "1 restart"))

	if !testing.expect(t, publish_rows(&r, ONE_OF_EACH[:], len(ONE_OF_EACH))) {return}
	testing.expect(t, r.sh.dirty)
	draw(t, &r)
	testing.expect(t, drawn(&r, "noko session show 7"))
}
