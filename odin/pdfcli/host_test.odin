#+test
#+build darwin
package pdfcli

// The host's guard, file operations and signal setup against scripted
// descriptor, native and signal tables. No real descriptor is touched, no PDF is
// parsed and no process is started.

import "core:c"
import "core:mem"
import "core:strings"
import "core:testing"
import pdf "../../vendor/odin-pdf"

@(private = "file") EIO :: c.int(5)

// --- the stderr guard --------------------------------------------------------------

@(private = "file")
Step :: enum u8 {
	None,
	Stat,
	Open,
	Dup,
	Redirect,
	Close_Null,
	Restore,
	Close_Saved,
}

// What a descriptor slot refers to.
@(private = "file")
Slot :: enum u8 {
	Free,
	Terminal,
	Null,
}

// The first `times` calls of `fail` return `code`. Also the native fake.
@(private = "file")
Guard_Fake :: struct {
	slots:              [8]Slot,
	fail:               Step,
	code:               c.int,
	times:              int,
	calls:              [Step]int,
	natives:            int,
	releases:           int,
	released_unguarded: int,
	unguarded:          int, // native work while stderr was open and not silenced
	load_status:        Load_Status,
}

@(private = "file")
step_error :: proc(f: ^Guard_Fake, step: Step) -> c.int {
	f.calls[step] += 1
	return f.code if step == f.fail && f.calls[step] <= f.times else 0
}

@(private = "file")
lowest :: proc(f: ^Guard_Fake, what: Slot) -> c.int {
	for slot, i in f.slots {
		if slot == .Free {
			f.slots[i] = what
			return c.int(i)
		}
	}
	return -1
}

@(private = "file")
guard_calls :: proc(f: ^Guard_Fake) -> Quiet_Calls {
	stat :: proc(user: rawptr, fd: c.int) -> c.int {
		f := (^Guard_Fake)(user)
		if err := step_error(f, .Stat); err != 0 {return err}
		return EBADF if f.slots[fd] == .Free else 0
	}
	open_null :: proc(user: rawptr) -> (c.int, c.int) {
		f := (^Guard_Fake)(user)
		if err := step_error(f, .Open); err != 0 {return -1, err}
		return lowest(f, .Null), 0
	}
	dup :: proc(user: rawptr, fd: c.int) -> (c.int, c.int) {
		f := (^Guard_Fake)(user)
		if err := step_error(f, .Dup); err != 0 {return -1, err}
		return lowest(f, f.slots[fd]), 0
	}
	dup2 :: proc(user: rawptr, from, to: c.int) -> c.int {
		f := (^Guard_Fake)(user)
		if err := step_error(f, .Redirect if f.slots[from] == .Null else .Restore); err != 0 {return err}
		f.slots[to] = f.slots[from]
		return 0
	}
	// A failed close releases the slot too, as Darwin does.
	close :: proc(user: rawptr, fd: c.int) -> c.int {
		f := (^Guard_Fake)(user)
		step := Step.Close_Null if f.slots[fd] == .Null else .Close_Saved
		f.slots[fd] = .Free
		return step_error(f, step)
	}
	return Quiet_Calls{user = f, stat = stat, open_null = open_null, dup = dup, dup2 = dup2, close = close}
}

@(private = "file")
native_seen :: proc(f: ^Guard_Fake) {
	f.natives += 1
	if f.slots[2] == .Terminal {f.unguarded += 1}
}

// Behaves like the library: text units and outline rows are owned through `a`.
@(private = "file")
native_calls :: proc(f: ^Guard_Fake) -> Native_Calls {
	load :: proc(user: rawptr, bytes: []u8, want_text: bool) -> (Doc, Doc_Facts) {
		f := (^Guard_Fake)(user)
		native_seen(f)
		if f.load_status != .Ok {return {}, Doc_Facts{status = f.load_status}}
		return Doc{data = rawptr(uintptr(1)), cg = rawptr(uintptr(1))}, Doc_Facts{status = .Ok, page_count = 3}
	}
	geometry :: proc(user: rawptr, doc: Doc, page: u32) -> (crop, media: Rect, angle: i32, ok: bool) {
		native_seen((^Guard_Fake)(user))
		return {}, {}, 90, true
	}
	text :: proc(user: rawptr, doc: Doc, page: u32, max_units: u64, a: mem.Allocator) -> Page_Units {
		native_seen((^Guard_Fake)(user))
		units, err := make([]u16, 4, a)
		if err != nil {return Page_Units{status = .No_Memory}}
		return Page_Units{status = .Ok, units = units, total_units = 4}
	}
	outline :: proc(user: rawptr, doc: Doc, a: mem.Allocator) -> Outline_Result {
		native_seen((^Guard_Fake)(user))
		rows, rows_error := make([]type_of(Outline_Result{}.items[0]), 1, a)
		if rows_error != nil {return Outline_Result{status = .No_Memory}}
		title, title_error := strings.clone("row", a)
		if title_error != nil {
			delete(rows, a)
			return Outline_Result{status = .No_Memory}
		}
		rows[0].title = title
		return Outline_Result{status = .Ok, items = rows, allocator = a}
	}
	agrees :: proc(user: rawptr, bytes: []u8, pages: int) -> bool {
		native_seen((^Guard_Fake)(user))
		return true
	}
	close :: proc(user: rawptr, doc: ^Doc) {
		f := (^Guard_Fake)(user)
		f.releases += 1
		if f.slots[2] == .Terminal {f.released_unguarded += 1}
		doc^ = {}
	}
	return Native_Calls{user = f, load = load, geometry = geometry, text = text, outline = outline, agrees = agrees, close = close}
}

@(private = "file")
Operation :: enum u8 {
	Load,
	Geometry,
	Text,
	Outline,
	Agree,
	Write_Agree,
}

// Runs one guarded operation and releases what it handed out. True when it
// published its result; a refused one must publish nothing.
@(private = "file")
guarded_succeeds :: proc(t: ^testing.T, f: ^Guard_Fake, op: Operation, a: mem.Allocator) -> bool {
	calls, native := guard_calls(f), native_calls(f)
	switch op {
	case .Load:
		doc, facts := load_guarded(calls, native, nil, false)
		if facts.status == .Ok {
			native.close(f, &doc)
			f.releases -= 1 // the caller's own release
			return true
		}
		testing.expect(t, doc.data == nil && facts.page_count == 0)
	case .Geometry:
		_, _, angle, ok := geometry_guarded(calls, native, {}, 1)
		testing.expect(t, ok || angle == 0)
		return ok
	case .Text:
		units := text_guarded(calls, native, {}, 1, 8, a)
		if units.status == .Ok {
			delete(units.units, a)
			return true
		}
		testing.expect(t, units.units == nil && units.total_units == 0)
	case .Outline:
		result := outline_guarded(calls, native, {}, a)
		if result.status == .Ok {
			delete(result.items[0].title, a)
			delete(result.items, a)
			return true
		}
		testing.expect(t, result.items == nil)
	case .Agree:
		return agree_guarded(calls, native, nil, 3)
	case .Write_Agree:
		return write_agree_guarded(calls, native, nil, 3, false)
	}
	return false
}

@(test)
guard_faults_refuse_every_native_result :: proc(t: ^testing.T) {
	Fault :: struct {
		code:  c.int,
		times: int,
	}
	// A lasting error, a lasting interruption and one that ends at the limit.
	faults := [?]Fault{{EIO, max(int)}, {EINTR, max(int)}, {EINTR, HOST_TRIES - 1}}
	closed_sets := [?]bit_set[0 ..< 3]{{}, {0}, {1}, {0, 1}, {2}, {0, 1, 2}}

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	for closed in closed_sets {
		for step in Step {
			for fault in faults {
				for op in Operation {
					f := Guard_Fake{fail = step, code = fault.code, times = fault.times}
					for i in 0 ..< 3 {
						if i not_in closed {f.slots[i] = .Terminal}
					}
					before := f.slots
					ok := guarded_succeeds(t, &f, op, a)

					silent := 2 not_in closed
					closes_once := step == .Close_Null || step == .Close_Saved
					recovers := fault.times < HOST_TRIES && !closes_once
					// A closed stderr needs only the probe, which must still
					// answer that it is closed.
					want := step == .None || recovers || !silent && step != .Stat
					refused_before := !want && step != .Restore && step != .Close_Saved
					testing.expectf(t, ok == want, "%v %v %v closed %v: %v", op, step, fault, closed, ok)
					testing.expectf(t, f.natives == (0 if refused_before else 1), "%v %v %v closed %v: %d native calls", op, step, fault, closed, f.natives)
					testing.expect_value(t, f.unguarded, 0)
					testing.expect_value(t, f.released_unguarded if op == .Write_Agree else 0, 0)

					// The guard releases what a refused load acquired; the write
					// agreement releases its own document in every case.
					releases := 0
					if f.natives == 1 && (op == .Write_Agree || op == .Load && !want) {releases = 1}
					testing.expectf(t, f.releases == releases, "%v %v %v closed %v: %d releases", op, step, fault, closed, f.releases)

					// Nothing is left open. Only a failed restore leaves stderr silenced.
					after := before
					if silent && !want && step == .Restore {after[2] = .Null}
					testing.expectf(t, f.slots == after, "%v %v %v closed %v: slots %v", op, step, fault, closed, f.slots)

					// Finite attempts, and a close is never retried.
					if step == .Stat || silent && step != .None {
						attempts := 1 if closes_once || fault.code != EINTR else HOST_TRIES
						// One descriptor table call per step, so a recovered step
						// ends on its last permitted attempt.
						testing.expectf(t, f.calls[step] == attempts, "%v %v %v closed %v: %d attempts", op, step, fault, closed, f.calls[step])
					}
				}
			}
		}
	}
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
write_agreement_keeps_plain_and_encrypted_answers :: proc(t: ^testing.T) {
	Case :: struct {
		status:    Load_Status,
		pages:     int,
		encrypted: bool,
		want:      bool,
	}
	for k in ([]Case {
		{.Ok, 3, false, true}, {.Ok, 4, false, false}, {.Ok, 3, true, false},
		{.Encrypted, 3, true, true}, {.Encrypted, 3, false, false}, {.Invalid, 3, false, false},
	}) {
		f := Guard_Fake{load_status = k.status}
		f.slots[0], f.slots[1], f.slots[2] = .Terminal, .Terminal, .Terminal
		got := write_agree_guarded(guard_calls(&f), native_calls(&f), nil, k.pages, k.encrypted)
		testing.expectf(t, got == k.want, "%v: %v", k, got)
		testing.expect_value(t, f.releases, 1 if k.status == .Ok else 0)
		testing.expect_value(t, f.released_unguarded, 0)
	}
}

// Fails the fail_at-th allocation, counted from one, and passes the rest.
@(private = "file")
Nth_Refused :: struct {
	inner:             mem.Allocator,
	fail_at, requests: int,
}

@(private = "file")
nth_refused_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
	location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Nth_Refused)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		f.requests += 1
		if f.requests == f.fail_at {return nil, .Out_Of_Memory}
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old_memory, old_size, location)
}

// The fake's rows and title are its two allocations.
@(test)
a_refused_outline_fixture_publishes_no_partial_title :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	for fail_at in 1 ..= 3 {
		f: Guard_Fake
		refusing := Nth_Refused{inner = mem.tracking_allocator(&track), fail_at = fail_at}
		result := native_calls(&f).outline(&f, {}, mem.Allocator{nth_refused_proc, &refusing})
		if fail_at <= 2 {
			testing.expect(t, result.status == .No_Memory && result.items == nil)
		} else {
			testing.expect(t, result.status == .Ok && len(result.items) == 1 && result.items[0].title == "row")
			pdf.release_outline(&result)
		}
		testing.expectf(t, len(track.allocation_map) == 0, "refusal %d: %d blocks", fail_at, len(track.allocation_map))
	}
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// --- the command's last release -----------------------------------------------------

// A host whose document calls are plain fakes and whose checked release runs the
// guard on the scripted tables, so an injected fault meets only the release.
@(private = "file")
Released :: struct {
	guard:   Guard_Fake,
	angle:   i32,
	facts:   Maybe(Doc_Facts), // what the load says, when not the usual three pages
	written: int,
	error:   [512]u8,
	error_n: int,
}

@(private = "file")
released_host :: proc(f: ^Released, checked: bool) -> Host {
	snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot {
		header := "%PDF-1.7\n"
		bytes, err := make([]u8, len(header), a)
		if err != nil {return Snapshot{status = .No_Memory}}
		copy(bytes, header)
		return Snapshot{status = .Ok, bytes = bytes}
	}
	load :: proc(ctx: rawptr, bytes: []u8, want_text: bool) -> (Doc, Doc_Facts) {
		if facts, given := (^Released)(ctx).facts.?; given {
			if facts.status != .Ok {return {}, facts}
			return Doc{data = rawptr(uintptr(1)), cg = rawptr(uintptr(1))}, facts
		}
		return Doc{data = rawptr(uintptr(1)), cg = rawptr(uintptr(1))}, Doc_Facts{status = .Ok, page_count = 3, major = 1, minor = 7}
	}
	geometry :: proc(ctx: rawptr, doc: Doc, page: u32) -> (crop, media: Rect, angle: i32, ok: bool) {
		box := Rect{0, 0, 612, 792}
		return box, box, (^Released)(ctx).angle, true
	}
	close :: proc(ctx: rawptr, doc: ^Doc) {
		(^Released)(ctx).guard.releases += 1
		doc^ = {}
	}
	release :: proc(ctx: rawptr, doc: ^Doc) -> bool {
		f := (^Released)(ctx)
		return close_guarded(guard_calls(&f.guard), native_calls(&f.guard), doc)
	}
	write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
		f := (^Released)(ctx)
		if stream == .Out {
			f.written += len(data)
		} else {
			f.error_n += copy(f.error[f.error_n:], data)
		}
		return true
	}
	host := Host{ctx = f, snapshot = snapshot, load = load, geometry = geometry, close = close, write = write}
	if checked {host.release = release}
	return host
}

@(test)
a_failed_last_release_refuses_only_a_successful_result :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	Command :: struct {
		tail:  []string,
		angle: i32,
		code:  int, // of a clean release
	}
	clean_tail := []string{"pages", "in.pdf"}
	out_of_range := []string{"pages", "--pages", "9", "in.pdf"}
	native_failed: [512]u8
	refusal := render_error(native_failed[:], .Native_Failed)

	for closed_stderr in ([]bool{false, true}) {
		// A success, a page selection refused before rendering and a failed rendering.
		for command in ([]Command{{clean_tail, 0, 0}, {out_of_range, 0, 2}, {clean_tail, 45, exit_code(.Geometry_Invalid)}}) {
			clean: Released
			for step in Step {
				f := Released{guard = {fail = step, code = EIO, times = max(int)}, angle = command.angle}
				f.guard.slots[0], f.guard.slots[1] = .Terminal, .Terminal
				if !closed_stderr {f.guard.slots[2] = .Terminal}
				code := execute(command.tail, released_host(&f, true), a)
				testing.expectf(t, f.guard.releases == 1, "%v closed %v: %d releases", step, closed_stderr, f.guard.releases)
				if step == .None {
					clean = f
					testing.expect_value(t, code, command.code)
					testing.expect_value(t, f.written > 0, command.code == 0)
					continue
				}
				// A closed stderr needs only the probe.
				faulted := !closed_stderr || step == .Stat
				if faulted && command.code == 0 {
					testing.expectf(t, code == 1 && f.written == 0, "%v closed %v: exit %d, %d bytes", step, closed_stderr, code, f.written)
					testing.expect_value(t, string(f.error[:f.error_n]), refusal)
				} else {
					testing.expectf(t, code == command.code && f.written == clean.written, "%v closed %v: exit %d", step, closed_stderr, code)
					testing.expect_value(t, string(f.error[:f.error_n]), string(clean.error[:clean.error_n]))
				}
			}
		}
	}

	// A host with only the void close is still released once.
	legacy: Released
	code := execute(clean_tail, released_host(&legacy, false), a)
	testing.expect(t, code == 0 && legacy.written > 0 && legacy.guard.releases == 1)
	testing.expect(t, real_host().release != nil)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// --- interrupted file operations and the snapshot -----------------------------------

@(private = "file")
File_Fake :: struct {
	data:             string,
	size:             int, // the size fstat reports
	chunk:            int, // the most one read returns
	open_interrupts:  int,
	open_error:       c.int,
	stat_interrupts:  int,
	read_interrupts:  int, // before each read that returns
	stall_after:      int, // interrupt for ever from this offset; 0 never
	sync_interrupts:  int,
	sync_error:       c.int,
	close_error:      c.int,
	offset, pending:  int,
	opens, stats:     int,
	reads, closes:    int,
	syncs, loads:     int,
	written:          int,
}

@(private = "file")
file_calls :: proc(f: ^File_Fake) -> File_Calls {
	open :: proc(user: rawptr, path: cstring, flags: c.int) -> (c.int, c.int) {
		f := (^File_Fake)(user)
		f.opens += 1
		if f.opens <= f.open_interrupts {return -1, EINTR}
		if f.open_error != 0 {return -1, f.open_error}
		return 40, 0
	}
	stat :: proc(user: rawptr, fd: c.int, st: ^Stat_Words) -> c.int {
		f := (^File_Fake)(user)
		f.stats += 1
		if f.stats <= f.stat_interrupts {return EINTR}
		st[0] = u64(S_IFREG) << 32
		st[STAT_SIZE_OFFSET / 8] = u64(f.size)
		return 0
	}
	read :: proc(user: rawptr, fd: c.int, dst: []u8) -> (int, c.int) {
		f := (^File_Fake)(user)
		f.reads += 1
		if f.stall_after > 0 && f.offset >= f.stall_after {return -1, EINTR}
		if f.pending < f.read_interrupts {
			f.pending += 1
			return -1, EINTR
		}
		f.pending = 0
		n := copy(dst[:min(len(dst), f.chunk)], f.data[f.offset:])
		f.offset += n
		return n, 0
	}
	close :: proc(user: rawptr, fd: c.int) -> c.int {
		f := (^File_Fake)(user)
		f.closes += 1
		return f.close_error
	}
	sync :: proc(user: rawptr, fd: c.int) -> c.int {
		f := (^File_Fake)(user)
		f.syncs += 1
		if f.syncs <= f.sync_interrupts {return EINTR}
		return f.sync_error
	}
	return File_Calls{user = f, open = open, stat = stat, read = read, close = close, sync = sync}
}

@(private = "file")
five :: proc() -> File_Fake {
	return File_Fake{data = "abcde", size = 5, chunk = 2}
}

@(private = "file")
refuse_allocation :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

// One live block. A release that does not name its pointer and exact size is
// refused: a tracking allocator alone accepts a shorter view of the block.
@(private = "file")
Sized :: struct {
	inner:              mem.Allocator,
	block:              rawptr,
	size:               int,
	released:           int, // the size of the last accepted release
	releases, refusals: int,
}

@(private = "file")
sized_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
	location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Sized)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		out, err := s.inner.procedure(s.inner.data, mode, size, alignment, old_memory, old_size, location)
		if err == nil {s.block, s.size = raw_data(out), size}
		return out, err
	case .Free:
		if old_memory != s.block || old_size != s.size {
			s.refusals += 1
			return nil, .Invalid_Argument
		}
		out, err := s.inner.procedure(s.inner.data, mode, size, alignment, old_memory, old_size, location)
		if err == nil {
			s.releases += 1
			s.released, s.block, s.size = old_size, nil, 0
		}
		return out, err
	}
	return nil, .Mode_Not_Implemented
}

// Takes six bytes from `s`, asks it to release only five and then releases all
// six. A refused setup is returned before either release: slicing the missing
// block would trap.
@(private = "file")
release_shorter_view :: proc(t: ^testing.T, s: ^Sized, live: ^mem.Tracking_Allocator) -> (setup: mem.Allocator_Error) {
	a := mem.Allocator{sized_proc, s}
	block, err := make([]u8, 6, a)
	if err != nil {return err}
	refused := delete(block[:5], a)
	testing.expect(t, refused == .Invalid_Argument && s.refusals == 1 && s.releases == 0)
	testing.expect_value(t, len(live.allocation_map), 1)
	released := delete(block, a)
	testing.expect(t, released == .None && s.released == 6)
	return .None
}

@(test)
a_shorter_view_does_not_release_a_block :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	// Control: a refusing allocator ends in a setup error and asks for no release.
	unavailable := Sized{inner = mem.Allocator{refuse_allocation, nil}}
	testing.expect_value(t, release_shorter_view(t, &unavailable, &track), mem.Allocator_Error.Out_Of_Memory)
	testing.expect(t, unavailable.refusals == 0 && unavailable.releases == 0 && unavailable.block == nil)

	s := Sized{inner = mem.tracking_allocator(&track)}
	testing.expect_value(t, release_shorter_view(t, &s, &track), mem.Allocator_Error.None)
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
snapshots_bound_interruptions_and_close_before_returning :: proc(t: ^testing.T) {
	Case :: struct {
		name:    string,
		fake:    File_Fake,
		status:  Snapshot_Status,
		closes:  int,
		refused: bool, // no allocation succeeds
		freed:   int, // the size of the one buffer that was released, 0 for none
	}
	with :: proc(change: proc(f: ^File_Fake)) -> File_Fake {
		f := five()
		change(&f)
		return f
	}
	cases := [?]Case {
		{"clean", five(), .Ok, 1, false, 6},
		{"open recovers", with(proc(f: ^File_Fake) {f.open_interrupts = HOST_TRIES - 1}), .Ok, 1, false, 6},
		{"open exhausted", with(proc(f: ^File_Fake) {f.open_interrupts = HOST_TRIES}), .Open_Failed, 0, false, 0},
		{"symlink", with(proc(f: ^File_Fake) {f.open_error = ELOOP}), .Not_Regular, 0, false, 0},
		{"stat recovers", with(proc(f: ^File_Fake) {f.stat_interrupts = HOST_TRIES - 1}), .Ok, 1, false, 6},
		{"stat exhausted", with(proc(f: ^File_Fake) {f.stat_interrupts = HOST_TRIES}), .Open_Failed, 1, false, 0},
		// Three reads with bytes and one at the end, each after the most
		// interruptions: progress starts the count again.
		{"read recovers", with(proc(f: ^File_Fake) {f.read_interrupts = HOST_TRIES - 1}), .Ok, 1, false, 6},
		{"read exhausted", with(proc(f: ^File_Fake) {f.stall_after = 2}), .Read_Failed, 1, false, 6},
		{"close refused", with(proc(f: ^File_Fake) {f.close_error = EIO}), .Read_Failed, 1, false, 6},
		{"close interrupted", with(proc(f: ^File_Fake) {f.close_error = EINTR}), .Read_Failed, 1, false, 6},
		{"changed, close refused", with(proc(f: ^File_Fake) {f.size = 6; f.close_error = EIO}), .Changed, 1, false, 7},
		{"no memory", five(), .No_Memory, 1, true, 0},
	}

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	for k in cases {
		f := k.fake
		sized := Sized{inner = mem.tracking_allocator(&track)}
		a := mem.Allocator{refuse_allocation, nil} if k.refused else mem.Allocator{sized_proc, &sized}
		snap := snapshot_with(file_calls(&f), "in.pdf", a)
		testing.expectf(t, snap.status == k.status, "%s: %v", k.name, snap.status)
		testing.expectf(t, f.closes == k.closes, "%s: %d closes", k.name, f.closes)
		if k.status == .Ok {
			testing.expectf(t, string(snap.bytes) == "abcde" && len(snap.backing) == 6, "%s: bytes", k.name)
			release_snapshot(snap, a)
		} else {
			testing.expectf(t, snap.bytes == nil && snap.backing == nil, "%s: bytes published", k.name)
		}
		testing.expectf(t, len(track.allocation_map) == 0, "%s: a buffer is left", k.name)
		testing.expectf(t, sized.releases == (1 if k.freed > 0 else 0) && sized.released == k.freed && sized.refusals == 0,
			"%s: %d releases of %d bytes, %d refused", k.name, sized.releases, sized.released, sized.refusals)
		switch k.name {
		case "open exhausted": testing.expect_value(t, f.opens, HOST_TRIES)
		case "stat exhausted": testing.expect_value(t, f.stats, HOST_TRIES)
		case "read exhausted": testing.expect_value(t, f.reads, 1 + HOST_TRIES)
		}
	}
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// Only a snapshot that was read and closed reaches the native load.
@(test)
a_failed_snapshot_is_never_loaded :: proc(t: ^testing.T) {
	Run :: struct {
		close_error: c.int,
		loads:       int,
	}
	snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot {
		return snapshot_with(file_calls((^File_Fake)(ctx)), path, a)
	}
	load :: proc(ctx: rawptr, bytes: []u8, want_text: bool) -> (Doc, Doc_Facts) {
		(^File_Fake)(ctx).loads += 1
		return {}, Doc_Facts{status = .Invalid}
	}
	write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
		if stream == .Out {(^File_Fake)(ctx).written += len(data)}
		return true
	}
	for k in ([]Run{{0, 1}, {EIO, 0}}) {
		f := File_Fake{data = "%PDF-1.7\n", size = 9, chunk = 64, close_error = k.close_error}
		code := execute({"info", "in.pdf"}, Host{ctx = &f, snapshot = snapshot, load = load, write = write}, context.allocator)
		testing.expect(t, code != 0)
		testing.expect_value(t, f.loads, k.loads)
		testing.expect_value(t, f.written, 0)
		testing.expect_value(t, f.closes, 1)
	}
}

@(test)
directory_sync_and_secret_calls_are_bounded :: proc(t: ^testing.T) {
	recovered := File_Fake{open_interrupts = HOST_TRIES - 1}
	fd, err := open_dir_with(file_calls(&recovered), "out")
	testing.expect(t, fd == 40 && err == .None && recovered.opens == HOST_TRIES)
	stuck := File_Fake{open_interrupts = max(int)}
	_, err = open_dir_with(file_calls(&stuck), "out")
	testing.expect(t, err == .Denied && stuck.opens == HOST_TRIES)
	absent := File_Fake{open_error = E_NOENT}
	_, err = open_dir_with(file_calls(&absent), "out")
	testing.expect(t, err == .Missing && absent.opens == 1)

	synced := File_Fake{sync_interrupts = HOST_TRIES - 1}
	testing.expect(t, sync_bounded(file_calls(&synced), 7) == .None && synced.syncs == HOST_TRIES)
	never := File_Fake{sync_interrupts = max(int)}
	testing.expect(t, sync_bounded(file_calls(&never), 7) == .Io && never.syncs == HOST_TRIES)
	failed := File_Fake{sync_error = EIO}
	testing.expect(t, sync_bounded(file_calls(&failed), 7) == .Io && failed.syncs == 1)

	secret: [8]u8
	unopened := File_Fake{open_interrupts = max(int)}
	n, status := secret_with(file_calls(&unopened), "password", secret[:])
	testing.expect(t, n == 0 && status == .Open_Failed && unopened.opens == HOST_TRIES && unopened.closes == 0)
	linked := File_Fake{open_error = ELOOP}
	_, status = secret_with(file_calls(&linked), "password", secret[:])
	testing.expect(t, status == .Not_Regular && linked.closes == 0)
	unstated := File_Fake{stat_interrupts = max(int)}
	_, status = secret_with(file_calls(&unstated), "password", secret[:])
	testing.expect(t, status == .Open_Failed && unstated.stats == HOST_TRIES && unstated.closes == 1)
}

// --- the signal setup of process_main ---------------------------------------------

@(private = "file")
Routes :: struct {
	refuse:               bool,
	installs:             int,
	inspect, write, read: int,
}

@(test)
a_refused_sigpipe_installation_dispatches_nothing :: proc(t: ^testing.T) {
	install :: proc(user: rawptr, sig: c.int, act: ^Sigaction) -> c.int {
		r := (^Routes)(user)
		if sig == SIGPIPE && act.handler == SIG_IGN {r.installs += 1}
		return -1 if r.refuse else 0
	}
	inspect :: proc(user: rawptr, tail: []string) -> int {
		(^Routes)(user).inspect += 1
		return 21
	}
	write :: proc(user: rawptr, tail: []string) -> int {
		(^Routes)(user).write += 1
		return 22
	}
	read :: proc(user: rawptr, tail: []string) -> int {
		(^Routes)(user).read += 1
		return 23
	}
	Case :: struct {
		verb: string,
		code: int,
		want: [3]int, // inspect, write, read
	}
	for refuse in ([]bool{true, false}) {
		for k in ([]Case{{"validate", 21, {1, 0, 0}}, {"merge", 22, {0, 1, 0}}, {"info", 23, {0, 0, 1}}}) {
			r := Routes{refuse = refuse}
			code := process_with({user = &r, install = install, inspect = inspect, write = write, read = read}, {k.verb, "in.pdf"})
			testing.expect_value(t, code, 1 if refuse else k.code)
			testing.expect_value(t, r.installs, 1)
			testing.expect_value(t, [3]int{r.inspect, r.write, r.read}, ([3]int{} if refuse else k.want))
		}
	}
}

@(test)
metadata_is_withheld_when_the_last_release_fails :: proc(t: ^testing.T) {
	header := "%PDF-1.7\n"
	bytes := make([]u8, len(header), context.temp_allocator)
	copy(bytes, header)

	Case :: struct {
		facts: Doc_Facts,
		want:  Info_Outcome, // of a clean release
	}
	cases := []Case{
		{{status = .Ok, page_count = 3, major = 1, minor = 7}, {pages = 3, major = 1, minor = 7}},
		{{status = .Ok, page_count = 0, major = 1, minor = 7}, {stop = .Invalid_Pdf}},
		{{status = .Ok, page_count = MAX_DOC_PAGES + 1, major = 1, minor = 7}, {stop = .Too_Many_Pages}},
		{{status = .Ok, page_count = 3, major = 100, minor = 7}, {stop = .Native_Failed}},
		{{status = .Invalid}, {stop = .Invalid_Pdf}},
		{{status = .Encrypted}, {stop = .Encrypted}},
		{{status = .No_Memory}, {stop = .No_Memory}},
	}
	for closed_stderr in ([]bool{false, true}) {
		for c, i in cases {
			for step in Step {
				f := Released{guard = {fail = step, code = EIO, times = max(int)}, facts = c.facts}
				f.guard.slots[0], f.guard.slots[1] = .Terminal, .Terminal
				if !closed_stderr {f.guard.slots[2] = .Terminal}
				got := info_with(released_host(&f, true), bytes)
				loaded := c.facts.status == .Ok
				testing.expectf(t, f.guard.releases == (1 if loaded else 0), "case %d, %v closed %v: %d releases", i, step, closed_stderr, f.guard.releases)
				want := c.want
				// A closed stderr needs only the probe. Setup, restoration and the
				// saved close each fail the release, which only a success reports.
				faulted := loaded && step != .None && (!closed_stderr || step == .Stat)
				if faulted && want.stop == .None {want = {stop = .Native_Failed}}
				testing.expectf(t, got == want, "case %d, %v closed %v: %v", i, step, closed_stderr, got)
				testing.expect_value(t, f.guard.released_unguarded if step == .None else 0, 0)
			}
		}
	}

	// A host with only the void close still releases once and keeps the result.
	legacy: Released
	got := info_with(released_host(&legacy, false), bytes)
	testing.expect_value(t, got, Info_Outcome{pages = 3, major = 1, minor = 7})
	testing.expect_value(t, legacy.guard.releases, 1)

	// Refused before any load.
	testing.expect_value(t, info_with(released_host(&legacy, true), nil), Info_Outcome{stop = .Input_Empty})
	testing.expect_value(t, legacy.guard.releases, 1)
}
