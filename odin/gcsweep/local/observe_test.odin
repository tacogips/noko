#+test
#+build darwin
package gcsweep_local

import gs ".."
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

// Fixtures live below `.raven` of the private directory the gate runs in.
@(private = "file")
fixture :: proc() -> string {
	template := [?]u8{'.', 'r', 'a', 'v', 'e', 'n', '/', 'g', 'c', '.', 'X', 'X', 'X', 'X', 'X', 'X', 0}
	assert(posix.mkdtemp(raw_data(template[:])) != nil)
	root, ok := canonical_directory(string(cstring(raw_data(template[:]))), context.temp_allocator)
	assert(ok)
	return root
}

@(private = "file")
path :: proc(root, relative: string) -> cstring {
	return fmt.ctprintf("%s/%s", root, relative)
}

@(private = "file")
mode :: proc(bits: u16) -> posix.mode_t {
	return transmute(posix.mode_t)bits
}

@(private = "file")
dirs :: proc(root: string, relative: string) {
	rest := relative
	made := ""
	for part in strings.split_iterator(&rest, "/") {
		made = part if made == "" else fmt.tprintf("%s/%s", made, part)
		_ = posix.mkdir(path(root, made), mode(0o700))
	}
}

@(private = "file")
file :: proc(root, relative: string, size: int) {
	fd := posix.open(path(root, relative), {.WRONLY, .CREAT, .EXCL}, mode(0o600))
	assert(fd >= 0)
	for _ in 0 ..< size {
		b := [1]u8{'x'}
		assert(posix.write(fd, raw_data(b[:]), 1) == 1)
	}
	posix.close(fd)
}

@(private = "file")
later :: proc() -> i128 {
	return i128(time.to_unix_nanoseconds(time.now())) + 40 * gs.DAY_NANOS
}

@(private = "file")
times :: proc(root, relative: string) -> (posix.timespec, posix.timespec) {
	s: posix.stat_t
	assert(posix.lstat(path(root, relative), &s) == .OK)
	return s.st_mtim, s.st_ctim
}

@(test)
logs_are_listed_without_following_links_or_changing_them :: proc(t: ^testing.T) {
	root := fixture()
	dirs(root, ".noko/logs/sub")
	file(root, ".noko/logs/a.log", 3)
	file(root, ".noko/logs/.hidden", 5)
	assert(posix.symlink("a.log", path(root, ".noko/logs/link")) == .OK)
	before_m, before_c := times(root, ".noko/logs")
	o: Observation
	observation_init(&o, context.allocator)
	defer observation_destroy(&o)
	testing.expect_value(t, observe_logs(&o, root, {".noko", "logs"}), gs.Logs_State.Listed)
	names := [?]string{".hidden", "a.log", "link", "sub"}
	kinds := [?]gs.Entry_Kind{.Regular, .Regular, .Link, .Directory}
	testing.expect_value(t, len(o.entries), len(names))
	for e, i in o.entries {
		if i >= len(names) {break}
		testing.expect_value(t, e.name, names[i])
		testing.expect_value(t, e.kind, kinds[i])
	}
	// The identity of a leaf is what lstat reports for it.
	seen: posix.stat_t
	assert(posix.lstat(path(root, ".noko/logs/a.log"), &seen) == .OK)
	if len(o.entries) == len(names) {
		testing.expect_value(t, o.entries[1].links, u64(1))
		testing.expect_value(t, o.entries[1].ino, u64(seen.st_ino))
		testing.expect_value(t, o.entries[1].owner, u32(posix.geteuid()))
	}
	after_m, after_c := times(root, ".noko/logs")
	testing.expect(t, before_m == after_m && before_c == after_c)
	testing.expect_value(t, observe_logs(&o, root, {".noko", "absent"}), gs.Logs_State.Missing)
}

@(test)
unsafe_roots_links_and_modes_are_refused :: proc(t: ^testing.T) {
	root := fixture()
	testing.expect_value(t, directory_state(root, {".noko"}), Dir_State.Absent)
	testing.expect(t, !entry_present(root, {".noko", "nokoapp"}))
	dirs(root, "real/logs")
	assert(posix.symlink("real", path(root, ".noko")) == .OK)
	testing.expect_value(t, directory_state(root, {".noko"}), Dir_State.Unsafe)
	// A link on the way leaves absence unestablished.
	testing.expect(t, entry_present(root, {".noko", "missing"}))
	o: Observation
	observation_init(&o, context.allocator)
	defer observation_destroy(&o)
	testing.expect_value(t, observe_logs(&o, root, {".noko", "logs"}), gs.Logs_State.Unavailable)
	assert(posix.unlink(path(root, ".noko")) == .OK)
	dirs(root, ".noko/logs")
	assert(posix.chmod(path(root, ".noko/logs"), mode(0o755)) == .OK)
	testing.expect_value(t, observe_logs(&o, root, {".noko", "logs"}), gs.Logs_State.Unavailable)
	assert(posix.chmod(path(root, ".noko/logs"), mode(0o700)) == .OK)
	testing.expect_value(t, observe_logs(&o, root, {".noko", "logs"}), gs.Logs_State.Listed)

	data, state := read_config(root, context.temp_allocator)
	testing.expect_value(t, state, Config_Read.Absent)
	file(root, ".noko/config.json", 4)
	data, state = read_config(root, context.temp_allocator)
	testing.expect_value(t, state, Config_Read.Read)
	testing.expect_value(t, string(data), "xxxx")
	assert(posix.unlink(path(root, ".noko/config.json")) == .OK)
	assert(posix.symlink("missing", path(root, ".noko/config.json")) == .OK)
	_, state = read_config(root, context.temp_allocator)
	testing.expect_value(t, state, Config_Read.Unreadable)
}

@(test)
generated_trees_list_only_aged_safe_entries :: proc(t: ^testing.T) {
	root := fixture()
	dirs(root, ".noko/events/receipts/tree")
	dirs(root, ".noko/events/receipts/linked")
	dirs(root, ".noko/workflow-history/flow/snapshots/one")
	file(root, ".noko/events/receipts/b", 1)
	file(root, ".noko/events/receipts/tree/leaf", 1)
	file(root, ".noko/workflow-history/flow/snapshots/one/leaf", 1)
	file(root, ".noko/workflow-history/flow/note", 1)
	assert(posix.symlink("../b", path(root, ".noko/events/receipts/linked/link")) == .OK)
	o: Observation
	observation_init(&o, context.allocator)
	defer observation_destroy(&o)
	// Nothing is thirty days old yet.
	testing.expect(t, observe_generated(&o, root, {".noko"}, i128(time.to_unix_nanoseconds(time.now()))))
	testing.expect_value(t, len(o.aged), 0)
	testing.expect(t, observe_generated(&o, root, {".noko"}, later()))
	expected := [?]string{"events/receipts/b", "events/receipts/tree", "workflow-history/flow/snapshots/one"}
	testing.expect_value(t, len(o.aged), len(expected))
	for want, i in expected {
		if i < len(o.aged) {testing.expect_value(t, o.aged[i], want)}
	}
}

@(private = "file")
Faults :: struct {
	root:  string,
	point: Fault_Point,
	name:  string,
	act:   proc(root: string),
}

@(private = "file")
armed: Faults

@(private = "file")
inject :: proc(point: Fault_Point, name: string) {
	if armed.act == nil || point != armed.point || name != armed.name {return}
	act := armed.act
	armed.act = nil
	act(armed.root)
}

// Records each allocation and requires its release with the same size.
@(private = "file")
Sizes :: struct {
	at:         [8]rawptr,
	bytes:      [8]int,
	made:       int,
	freed:      int,
	mismatched: int,
}

@(private = "file")
sized_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Sizes)(data)
	backing := context.temp_allocator
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		out, err := backing.procedure(backing.data, mode, size, alignment, old, old_size, loc)
		if err == nil && size > 0 {
			if s.made < len(s.at) {s.at[s.made], s.bytes[s.made] = raw_data(out), size}
			s.made += 1
		}
		return out, err
	case .Free:
		if old == nil {return nil, nil}
		s.freed += 1
		known := false
		for i in 0 ..< min(s.made, len(s.at)) {
			if s.at[i] == old && s.bytes[i] == old_size {known, s.at[i] = true, nil}
		}
		if !known {s.mismatched += 1}
		return nil, nil
	}
	return nil, .Mode_Not_Implemented
}

when FAULTS {
	// Reads of one read_config call, set up by the case that arms them.
	@(private = "file")
	Script :: struct {
		probe:     bool, // the reads to disturb: the end probe or the content
		interrupt: [2]int, // interruptions before and after the one short read
		calls:     int, // disturbed reads so far
		closes:    int,
		failing:   string, // the handle whose close reports a failure
		act:       proc(), // runs once before the first disturbed read
	}

	@(private = "file")
	script: Script

	@(private = "file")
	scripted_read :: proc(probe: bool) -> Read_Fault {
		if probe != script.probe {return .None}
		if script.act != nil {
			act := script.act
			script.act = nil
			act()
		}
		call := script.calls
		script.calls += 1
		if call < script.interrupt[0] {return .Interrupt}
		if call == script.interrupt[0] {return .One_Byte}
		if call <= script.interrupt[0] + script.interrupt[1] {return .Interrupt}
		return .None
	}

	@(private = "file")
	scripted_close :: proc(name: string) -> bool {
		script.closes += 1
		return name == script.failing
	}

	@(private = "file")
	script_root: string // lifetime: temporary memory of the running test

	// Read the fixture's configuration under `plan` and require every
	// allocation to be released exactly.
	@(private = "file")
	expect_config :: proc(t: ^testing.T, plan: Script, want: Config_Read, text: string, loc := #caller_location) {
		script = plan
		sizes: Sizes
		data, state := read_config(script_root, mem.Allocator{sized_proc, &sizes})
		testing.expect_value(t, state, want, loc = loc)
		testing.expect_value(t, string(data), text, loc = loc)
		if state != .Read {testing.expect(t, data == nil, "partial output", loc = loc)}
		delete(data, mem.Allocator{sized_proc, &sizes})
		testing.expect(t, sizes.freed == sizes.made && sizes.mismatched == 0, "unbalanced release", loc = loc)
	}

	@(private = "file")
	bounded_config_reads :: proc(t: ^testing.T) {
		script_root = fixture()
		dirs(script_root, ".noko")
		read_fault, close_fault = scripted_read, scripted_close
		defer read_fault, close_fault = nil, nil

		file(script_root, ".noko/config.json", 0)
		expect_config(t, {}, .Read, "")
		testing.expect_value(t, script.closes, 3)
		assert(posix.unlink(path(script_root, ".noko/config.json")) == .OK)
		file(script_root, ".noko/config.json", 4)

		// The seventeenth consecutive interruption gives up; sixteen, one
		// byte, sixteen more and the rest complete.
		expect_config(t, {interrupt = {17, 0}}, .Unreadable, "")
		testing.expect_value(t, script.calls, 17)
		expect_config(t, {interrupt = {16, 16}}, .Read, "xxxx")
		testing.expect_value(t, script.calls, 34)
		// The end probe is bounded on its own.
		expect_config(t, {probe = true, interrupt = {17, 0}}, .Unreadable, "")
		testing.expect_value(t, script.calls, 17)
		expect_config(t, {probe = true, interrupt = {16, 0}}, .Read, "xxxx")
		testing.expect_value(t, script.calls, 17)

		// The file grows before the end probe, then shrinks before the read.
		expect_config(t, {probe = true, act = proc() {
			fd := posix.open(path(script_root, ".noko/config.json"), {.WRONLY, .APPEND})
			assert(fd >= 0)
			extra := [1]u8{'y'}
			assert(posix.write(fd, raw_data(extra[:]), 1) == 1)
			posix.close(fd)
		}}, .Unreadable, "")
		assert(posix.unlink(path(script_root, ".noko/config.json")) == .OK)
		file(script_root, ".noko/config.json", 4)
		expect_config(t, {act = proc() {
			assert(posix.truncate(path(script_root, ".noko/config.json"), 2) == .OK)
		}}, .Unreadable, "")
		assert(posix.unlink(path(script_root, ".noko/config.json")) == .OK)
		file(script_root, ".noko/config.json", 4)

		for name in ([]string{"config.json", ".noko", "base"}) {
			expect_config(t, {failing = name}, .Unreadable, "")
			testing.expectf(t, script.closes == 3, "%s: %d closes", name, script.closes)
			expect_config(t, {}, .Read, "xxxx")
		}
		// A failed close outranks an ordinary absence.
		assert(posix.unlink(path(script_root, ".noko/config.json")) == .OK)
		expect_config(t, {}, .Absent, "")
		expect_config(t, {failing = "base"}, .Unreadable, "")
	}
}

@(test)
injected_swaps_and_changes_make_the_category_unavailable :: proc(t: ^testing.T) {
	when !FAULTS {
		testing.fail_now(t, "build the reader tests with GCSWEEP_FAULTS")
	} else {
		Case :: struct {
			point: Fault_Point,
			name:  string,
			act:   proc(root: string),
		}
		cases := [?]Case {
			// Target root swapped for another directory before it is opened.
			{.Before_Open, ".noko", proc(root: string) {
				assert(posix.rename(path(root, ".noko"), path(root, "old-root")) == 0)
				assert(posix.mkdir(path(root, ".noko"), mode(0o700)) == .OK)
				dirs(root, ".noko/logs")
			}},
			// Parent swapped for another directory before it is opened.
			{.Before_Open, "logs", proc(root: string) {
				assert(posix.rename(path(root, ".noko/logs"), path(root, ".noko/old")) == 0)
				assert(posix.mkdir(path(root, ".noko/logs"), mode(0o700)) == .OK)
			}},
			// An entry appears while the directory is read.
			{.Listed, "logs", proc(root: string) {file(root, ".noko/logs/new", 1)}},
			// A leaf vanishes before it is examined.
			{.Before_Leaf, "a.log", proc(root: string) {
				assert(posix.unlink(path(root, ".noko/logs/a.log")) == .OK)
			}},
			// Permissions of the directory change during the read.
			{.Listed, "logs", proc(root: string) {
				assert(posix.chmod(path(root, ".noko/logs"), mode(0o500)) == .OK)
			}},
		}
		fault_hook = inject
		defer fault_hook = nil
		// Every refusal must close what it opened.
		lowest_free := posix.dup(posix.FD(1))
		posix.close(lowest_free)
		defer {
			now_free := posix.dup(posix.FD(1))
			posix.close(now_free)
			testing.expect_value(t, now_free, lowest_free)
		}
		for c, i in cases {
			root := fixture()
			dirs(root, ".noko/logs")
			file(root, ".noko/logs/a.log", 3)
			armed = {root, c.point, c.name, c.act}
			o: Observation
			observation_init(&o, context.allocator)
			defer observation_destroy(&o)
			state := observe_logs(&o, root, {".noko", "logs"})
			testing.expectf(t, armed.act == nil, "fault %d did not run", i)
			testing.expectf(t, state == .Unavailable, "fault %d gave %v", i, state)
			// Leave the fixture removable.
			_ = posix.chmod(path(root, ".noko/logs"), mode(0o700))
		}
		bounded_config_reads(t)
	}
}


@(test)
automatic_config_read_fails_closed_on_allocation_and_unsafe_files :: proc(t: ^testing.T) {
	root := fixture()
	dirs(root, ".noko")
	file(root, ".noko/config.json", 4)
	data, state := read_config(root, mem.nil_allocator(), true)
	testing.expect_value(t, state, Config_Read.Unreadable)
	testing.expect(t, data == nil)
	data, state = read_config(root, context.allocator, true)
	testing.expect_value(t, state, Config_Read.Read)
	testing.expect_value(t, string(data), "xxxx")
	delete(data)
	assert(posix.link(path(root, ".noko/config.json"), path(root, ".noko/alias")) == .OK)
	data, state = read_config(root, context.allocator, true)
	testing.expect_value(t, state, Config_Read.Unreadable)
	testing.expect(t, data == nil)
	data, state = read_config(root, context.allocator)
	testing.expect_value(t, state, Config_Read.Read)
	delete(data)
}
