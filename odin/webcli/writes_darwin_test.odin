#+test
#+build darwin
package webcli

// The writer over real private directories and the real instance store, with
// its descriptor boundaries replaced by recording doubles.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import ins "../instances"
import store "../runstore"
import wa "../webactions"

@(private = "file")
PLAN :: `{"format":"noko-plan-1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
Places :: struct {
	root, definition, runs: string,
}

// What making the private fixture does on disk.
@(private = "file")
Fixture_Fs :: struct {
	user:      rawptr,
	resolve:   proc(user: rawptr, out: []u8) -> (n: int, ok: bool), // the base directory
	make_temp: proc(user: rawptr, template: cstring) -> bool,
	make_dir:  proc(user: rawptr, path: cstring) -> bool,
	make_file: proc(user: rawptr, path: cstring, text: string) -> bool,
}

@(private = "file")
disk_fixture_fs :: proc() -> Fixture_Fs {
	return {
		resolve = proc(user: rawptr, out: []u8) -> (int, bool) {
			resolved: [1024]u8
			base := posix.getenv("TMPDIR")
			if base == nil || posix.realpath(base, raw_data(resolved[:])) == nil {return 0, false}
			text := string(cstring(raw_data(resolved[:])))
			return copy(out, text), len(text) <= len(out)
		},
		make_temp = proc(user: rawptr, template: cstring) -> bool {
			return posix.mkdtemp(([^]u8)(template)) != nil
		},
		make_dir = proc(user: rawptr, path: cstring) -> bool {
			return posix.mkdir(path, {.IRUSR, .IWUSR, .IXUSR}) == .OK
		},
		make_file = proc(user: rawptr, path: cstring, text: string) -> bool {
			fd := posix.open(path, {.WRONLY, .CREAT, .EXCL}, posix.mode_t{.IRUSR, .IWUSR})
			if fd < 0 {return false}
			wrote := int(posix.write(fd, raw_data(text), len(text)))
			return posix.close(fd) == .OK && wrote == len(text)
		},
	}
}

@(private = "file")
places_release :: proc(p: Places, allocator: mem.Allocator) {
	for path in ([3]string{p.root, p.runs, p.definition}) {
		if len(path) > 0 {delete(path, allocator)}
	}
}

// A private directory holding a store, a run root and the definition. Every
// string is made before the first path inside it is used, so that a refused
// allocation reaches no system call with a partial path. The caller owns p.
@(private = "file")
places_in :: proc(fs: Fixture_Fs, allocator: mem.Allocator) -> (p: Places, ok: bool) {
	suffix :: "/writes.XXXXXX"
	template: [1100]u8
	n, found := fs.resolve(fs.user, template[:len(template) - len(suffix) - 1])
	if !found || n <= 0 {return}
	end := n + copy(template[n:], suffix)
	if !fs.make_temp(fs.user, cstring(raw_data(template[:]))) {return}
	dir := string(template[:end])

	held: Places
	croot, cruns, cdefinition: cstring
	kept := false
	defer {
		if croot != nil {delete(croot, allocator)}
		if cruns != nil {delete(cruns, allocator)}
		if cdefinition != nil {delete(cdefinition, allocator)}
		if !kept {places_release(held, allocator)}
	}
	err: mem.Allocator_Error
	held.root, err = strings.concatenate({dir, "/store"}, allocator)
	if err != nil {return}
	held.runs, err = strings.concatenate({dir, "/runs"}, allocator)
	if err != nil {return}
	held.definition, err = strings.concatenate({dir, "/plan.json"}, allocator)
	if err != nil {return}
	croot, err = strings.clone_to_cstring(held.root, allocator)
	if err != nil {return}
	cruns, err = strings.clone_to_cstring(held.runs, allocator)
	if err != nil {return}
	cdefinition, err = strings.clone_to_cstring(held.definition, allocator)
	if err != nil {return}

	if !fs.make_dir(fs.user, croot) || !fs.make_dir(fs.user, cruns) {return}
	if !fs.make_file(fs.user, cdefinition, PLAN) {return}
	kept = true
	return held, true
}

// Temporary strings live until the test returns.
@(private = "file")
places :: proc(t: ^testing.T) -> (p: Places, ok: bool) {
	p, ok = places_in(disk_fixture_fs(), context.temp_allocator)
	testing.expect(t, ok)
	return
}

@(private = "file")
name :: proc(text: string) -> (n: wa.Name) {
	n.n = u8(copy(n.b[:], text))
	return
}

@(private = "file")
call :: proc(w: ^Writer, request: wa.Request) -> (int, string) {
	held := request
	held.identity = name("alpha")
	out, err := make([]u8, 1536, context.temp_allocator)
	if err != nil {return 0, ""}
	return handle(w, &held, out)
}

// A writer whose one instance has been created from PLAN.
@(private = "file")
opened_writer :: proc(t: ^testing.T, p: Places, allocator: mem.Allocator) -> ^Writer {
	w := writer_open({root = p.root, profile = "local", scope = .User, definition = p.definition, runs = p.runs}, allocator)
	if !testing.expect(t, w != nil) {return nil}
	status, _ := call(w, {op = .Create, workflow = name("report")})
	if !testing.expect_value(t, status, 201) {
		writer_close(w)
		return nil
	}
	return w
}

// The entries of the run root, or -1 when they could not all be counted.
@(private = "file")
run_count :: proc(path: string) -> int {
	cpath, err := strings.clone_to_cstring(path, context.temp_allocator)
	if err != nil {return -1}
	return entry_count(cpath)
}

// Records what the fixture asked of the disk and touches nothing.
@(private = "file")
Recorded_Fs :: struct {
	temps, dirs, files, stray: int,
}

@(private = "file")
recorded_fs :: proc(r: ^Recorded_Fs) -> Fixture_Fs {
	return {
		user = r,
		resolve = proc(user: rawptr, out: []u8) -> (int, bool) {return copy(out, "/synthetic"), true},
		make_temp = proc(user: rawptr, template: cstring) -> bool {
			(^Recorded_Fs)(user).temps += 1
			return true
		},
		make_dir = proc(user: rawptr, path: cstring) -> bool {
			r := (^Recorded_Fs)(user)
			r.dirs += 1
			if !strings.has_prefix(string(path), "/synthetic/writes.XXXXXX/") {r.stray += 1}
			return true
		},
		make_file = proc(user: rawptr, path: cstring, text: string) -> bool {
			r := (^Recorded_Fs)(user)
			r.files += 1
			if string(path) != "/synthetic/writes.XXXXXX/plan.json" {r.stray += 1}
			return true
		},
	}
}

@(test)
writer_fixture_uses_no_path_after_a_refused_allocation :: proc(t: ^testing.T) {
	// Three paths and their three C strings.
	for target in -1 ..< 6 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
		state := Denying{backing = mem.tracking_allocator(&track), target = target}
		// lifetime: state and track outlive the fixture built in this iteration.
		allocator := mem.Allocator{denying, &state}
		seen: Recorded_Fs
		p, ok := places_in(recorded_fs(&seen), allocator)
		testing.expect_value(t, seen.temps, 1)
		testing.expect_value(t, seen.stray, 0)
		if target < 0 {
			testing.expect(t, ok)
			testing.expect_value(t, state.seen, 6)
			testing.expect_value(t, seen.dirs, 2)
			testing.expect_value(t, seen.files, 1)
			testing.expect_value(t, p.root, "/synthetic/writes.XXXXXX/store")
			testing.expect_value(t, p.runs, "/synthetic/writes.XXXXXX/runs")
			testing.expect_value(t, p.definition, "/synthetic/writes.XXXXXX/plan.json")
			places_release(p, allocator)
		} else {
			testing.expect(t, !ok)
			testing.expect_value(t, state.denied, 1)
			testing.expect_value(t, seen.dirs, 0)
			testing.expect_value(t, seen.files, 0)
			testing.expect_value(t, p, Places{})
		}
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}
}

// Replaces the directory that was just made with one of another mode.
@(private = "file")
Swapped :: struct {
	real:   Dir_Ops,
	swap:   bool,
	closes: int,
	name:   [128]u8, // of the last directory asked for
}

@(private = "file")
swapped_ops :: proc(s: ^Swapped) -> Dir_Ops {
	return {
		user = s,
		make = proc(user: rawptr, root_fd: i32, name: cstring) -> posix.Errno {
			s := (^Swapped)(user)
			s.name = {}
			copy(s.name[:len(s.name) - 1], string(name))
			made := s.real.make(s.real.user, root_fd, name)
			if s.swap && made == .NONE {
				if posix.unlinkat(posix.FD(root_fd), name, {.REMOVEDIR}) != .OK ||
				   posix.mkdirat(posix.FD(root_fd), name, {.IRUSR, .IXUSR}) != .OK {
					return .EIO
				}
			}
			return made
		},
		open = proc(user: rawptr, root_fd: i32, name: cstring) -> i32 {
			s := (^Swapped)(user)
			return s.real.open(s.real.user, root_fd, name)
		},
		close = proc(user: rawptr, fd: i32) {
			s := (^Swapped)(user)
			s.closes += 1
			s.real.close(s.real.user, fd)
		},
	}
}

@(test)
launch_leaves_a_replaced_run_directory_as_it_is :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	p, made := places(t)
	if !made {return}
	w := opened_writer(t, p, context.allocator)
	if w == nil {return}
	// lifetime: state outlives the writer that borrows it: it is declared before
	// the deferred close runs.
	state := Swapped{real = w.dirs, swap = true}
	defer writer_close(w)
	status, _ := call(w, {op = .Action, action = .Start, generation = 1})
	testing.expect_value(t, status, 200)

	w.dirs = swapped_ops(&state)
	code, body := call(w, {op = .Run, generation = 2})
	testing.expect_value(t, code, 500)
	testing.expect_value(t, body, `{"error":"storage"}`)
	testing.expect_value(t, state.closes, 1)
	testing.expect_value(t, w.entries[0].target.generation, u64(2))
	testing.expect(t, w.entries[0].target.phase == .Open && w.entries[0].session == nil)
	found := i32(posix.openat(posix.FD(w.runs_fd), cstring(&state.name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if !testing.expect(t, found >= 0) {return}
	meta, read := stat_fd(found)
	close_fd(found)
	testing.expect(t, read)
	testing.expect_value(t, meta.mode, u32(0o040500))

	// A directory that this launch makes, and then one that exists, both work.
	testing.expect(t, posix.unlinkat(posix.FD(w.runs_fd), cstring(&state.name[0]), {.REMOVEDIR}) == .OK)
	state.swap = false
	code, _ = call(w, {op = .Run, generation = 2})
	testing.expect_value(t, code, 202)
	drain(w)
	code, _ = call(w, {op = .Run, generation = w.entries[0].target.generation})
	testing.expect_value(t, code, 202)
	testing.expect_value(t, run_count(p.runs), 1)
}

// What the recording probe answers, and how often it was asked.
@(private = "file")
Probed_Root :: struct {
	reason: store.Reason,
	asked:  int,
}

@(private = "file")
refusing_acquire :: proc(out: ^store.Owner, root_fd: i32, device, inode: u64) -> (u64, store.Status) {
	state := (^Probed_Root)(context.user_ptr)
	state.asked += 1
	return 0, store.Status{reason = state.reason}
}

// runstore reports an ACL, and a failed ACL query, on the pinned directory as a
// refusal. Either one stops the launch before a directory, a thread or a new
// generation.
@(test)
launch_rechecks_the_privacy_of_the_run_root :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	p, made := places(t)
	if !made {return}
	w := opened_writer(t, p, context.allocator)
	if w == nil {return}
	defer writer_close(w)
	status, _ := call(w, {op = .Action, action = .Start, generation = 1})
	testing.expect_value(t, status, 200)

	real := w.probe
	state: Probed_Root
	context.user_ptr = &state
	w.probe.acquire = refusing_acquire
	for reason, i in ([?]store.Reason{.Policy, .IO}) {
		state.reason = reason
		code, body := call(w, {op = .Run, generation = 2})
		testing.expect_value(t, code, 500)
		testing.expect_value(t, body, `{"error":"storage"}`)
		testing.expect_value(t, state.asked, i + 1)
		testing.expect_value(t, w.entries[0].target.generation, u64(2))
		testing.expect(t, w.entries[0].target.phase == .Open && w.entries[0].session == nil)
		testing.expect_value(t, run_count(p.runs), 0)
	}
	// An unchanged private root still launches, and no lock is made there.
	w.probe = real
	code, _ := call(w, {op = .Run, generation = 2})
	testing.expect_value(t, code, 202)
	testing.expect_value(t, w.entries[0].target.generation, u64(3))
	testing.expect_value(t, run_count(p.runs), 1)
}

// A descriptor boundary that changes one thing about what it reads.
@(private = "file")
Script :: struct {
	content:                  []u8,
	at, chunk:                int,
	meta:                     Meta,
	inspections:              int,
	extra, fail_end:          bool,
	resized, replaced, later: bool, // later: the second inspection is refused
	interrupts, end_interrupts: int, // before the first byte and at the end
	reads:                    int,
}

@(private = "file")
scripted :: proc(s: ^Script) -> Definition_Io {
	return {
		user = s,
		inspect = proc(user: rawptr, fd: i32) -> (Meta, bool) {
			s := (^Script)(user)
			s.inspections += 1
			meta := s.meta
			if s.inspections > 1 {
				if s.resized {meta.size += 1}
				if s.replaced {meta.id.inode += 1}
				if s.later {return {}, false}
			}
			return meta, true
		},
		read = proc(user: rawptr, fd: i32, data: []u8) -> (int, posix.Errno) {
			s := (^Script)(user)
			s.reads += 1
			if s.interrupts > 0 {
				s.interrupts -= 1
				return -1, .EINTR
			}
			if s.at == len(s.content) {
				if s.end_interrupts > 0 {
					s.end_interrupts -= 1
					return -1, .EINTR
				}
				if s.fail_end {return -1, .EIO}
				if s.extra {
					data[0] = 'x'
					return 1, .NONE
				}
				return 0, .NONE
			}
			n := copy(data[:min(len(data), s.chunk)], s.content[s.at:])
			s.at += n
			return n, .NONE
		},
	}
}

@(private = "file")
admissible :: proc(size: int) -> Meta {
	return {id = {1, 2}, mode = 0o100600, uid = u32(posix.geteuid()), links = 1, size = u64(size)}
}

@(test)
definition_read_refuses_a_file_that_changed :: proc(t: ^testing.T) {
	text := "synthetic definition"
	content := transmute([]u8)text
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	allocator := mem.tracking_allocator(&track)
	base := Script{content = content, chunk = 3, meta = admissible(len(content))}

	whole := base
	whole.interrupts = 2
	data, ok := read_descriptor(scripted(&whole), 3, allocator)
	if testing.expect(t, ok) {
		testing.expect_value(t, string(data), text)
		delete(data, allocator)
	}

	grown, sized, moved, exposed, failed, short := base, base, base, base, base, base
	grown.extra = true
	sized.resized = true
	moved.replaced = true
	exposed.later = true
	failed.fail_end = true
	short.meta.size += 1
	for row in ([?]^Script{&grown, &sized, &moved, &exposed, &failed, &short}) {
		data, ok = read_descriptor(scripted(row), 3, allocator)
		testing.expect(t, !ok && data == nil)
		testing.expect_value(t, len(track.allocation_map), 0)
	}

	// Interrupts are bounded over the whole read, with the end probe: sixteen
	// are retried and the seventeenth refuses. The content takes seven reads.
	rows := [?]struct {
		before, at_end: int,
		accepted:       bool,
		reads:          int,
	}{
		{1000, 0, false, 17},
		{0, 1000, false, 24},
		{8, 8, true, 24},
		{9, 8, false, 24},
	}
	for row in rows {
		script := base
		script.interrupts, script.end_interrupts = row.before, row.at_end
		data, ok = read_descriptor(scripted(&script), 3, allocator)
		testing.expect_value(t, ok, row.accepted)
		testing.expect_value(t, script.reads, row.reads)
		if ok {delete(data, allocator)}
		testing.expect_value(t, len(track.allocation_map), 0)
	}

	// The end of the file exactly at the cap is valid.
	large, large_err := make([]u8, 1024 * 1024)
	if !testing.expect(t, large_err == nil) {return}
	defer delete(large)
	full := Script{content = large, chunk = len(large), meta = admissible(len(large))}
	data, ok = read_descriptor(scripted(&full), 3, allocator)
	if testing.expect(t, ok) {
		testing.expect_value(t, len(data), len(large))
		delete(data, allocator)
	}
	testing.expect_value(t, len(track.allocation_map), 0)
}

// The real definition followed by one more byte, as if it grew during the read.
@(private = "file")
grown_read :: proc(user: rawptr, fd: i32, data: []u8) -> (int, posix.Errno) {
	real := (^Definition_Io)(user)
	got, err := real.read(real.user, fd, data)
	if got == 0 && len(data) > 0 {
		data[0] = ' '
		return 1, .NONE
	}
	return got, err
}

@(test)
reload_keeps_the_old_plan_when_the_definition_grows :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	p, made := places(t)
	if !made {return}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	w := opened_writer(t, p, mem.tracking_allocator(&track))
	if w == nil {return}
	real := w.io
	live, held := raw_data(w.entries[0].live.source), len(track.allocation_map)
	w.io = {user = &real, inspect = real.inspect, read = grown_read, close = real.close}
	code, body := call(w, {op = .Reload, generation = 1})
	testing.expect_value(t, code, 500)
	testing.expect_value(t, body, `{"error":"definition_unavailable"}`)
	testing.expect_value(t, w.entries[0].target.generation, u64(1))
	testing.expect(t, raw_data(w.entries[0].live.source) == live)
	testing.expect_value(t, len(track.allocation_map), held)
	writer_close(w)
	testing.expect_value(t, len(track.allocation_map), 0)
}

// The disk boundary with chosen closes that report failure after closing.
@(private = "file")
Closing :: struct {
	real:      Definition_Io,
	fail:      [2]bool, // the file, which closes first, and its directory
	fail_read: bool,
	closes:    int,
}

@(private = "file")
closing_io :: proc(c: ^Closing) -> Definition_Io {
	return {
		user = c,
		inspect = proc(user: rawptr, fd: i32) -> (Meta, bool) {
			c := (^Closing)(user)
			return c.real.inspect(c.real.user, fd)
		},
		read = proc(user: rawptr, fd: i32, data: []u8) -> (int, posix.Errno) {
			c := (^Closing)(user)
			if c.fail_read {return -1, .EIO}
			return c.real.read(c.real.user, fd, data)
		},
		close = proc(user: rawptr, fd: i32) -> bool {
			c := (^Closing)(user)
			at := min(c.closes, len(c.fail) - 1)
			c.closes += 1
			closed := c.real.close(c.real.user, fd)
			return closed && !c.fail[at]
		},
	}
}

@(test)
definition_read_publishes_nothing_after_a_failed_close :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	p, made := places(t)
	if !made {return}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	allocator := mem.tracking_allocator(&track)
	parent, _, split := split_path(p.definition)
	if !testing.expect(t, split) {return}
	chain: Chain
	dir, walked := walk(parent, &chain)
	if !testing.expect(t, walked) {return}
	close_fd(dir)
	pinned := chain_last(&chain)
	real := disk_definition_io()

	clean := Closing{real = real}
	data, ok := read_definition(p.definition, pinned, closing_io(&clean), allocator)
	testing.expect_value(t, clean.closes, 2)
	if testing.expect(t, ok) {
		testing.expect_value(t, string(data), PLAN)
		delete(data, allocator)
	}
	for fail in ([?][2]bool{{true, false}, {false, true}, {true, true}, {false, false}}) {
		for fail_read in ([?]bool{false, true}) {
			if !fail_read && fail == {false, false} {continue}
			state := Closing{real = real, fail = fail, fail_read = fail_read}
			data, ok = read_definition(p.definition, pinned, closing_io(&state), allocator)
			testing.expect(t, !ok && data == nil)
			testing.expect_value(t, state.closes, 2)
			testing.expect_value(t, len(track.allocation_map), 0)
		}
	}

	// A reload over a failed close keeps the plan and the generation.
	w := opened_writer(t, p, allocator)
	if w == nil {return}
	// lifetime: state outlives every call that uses the writer's io.
	state := Closing{real = real}
	w.io = closing_io(&state)
	live, held := raw_data(w.entries[0].live.source), len(track.allocation_map)
	for fail in ([?][2]bool{{true, false}, {false, true}}) {
		state.fail, state.closes = fail, 0
		code, body := call(w, {op = .Reload, generation = 1})
		testing.expect_value(t, code, 500)
		testing.expect_value(t, body, `{"error":"definition_unavailable"}`)
		testing.expect_value(t, state.closes, 2)
		testing.expect_value(t, w.entries[0].target.generation, u64(1))
		testing.expect(t, raw_data(w.entries[0].live.source) == live)
		testing.expect_value(t, len(track.allocation_map), held)
	}
	state.fail, state.closes = {}, 0
	code, _ := call(w, {op = .Reload, generation = 1})
	testing.expect_value(t, code, 200)
	writer_close(w)
	testing.expect_value(t, len(track.allocation_map), 0)
}

// Moves the store aside and puts a byte-identical private copy at its path.
@(private = "file")
substitute_store :: proc(root: string) -> (kept: string, ok: bool) {
	kept = fmt.tprintf("%s.kept", root)
	if os.rename(root, kept) != nil || os.make_directory(root) != nil {return}
	if os.change_mode(root, os.Permissions{.Read_User, .Write_User, .Execute_User}) != nil {return}
	files, err := os.read_all_directory_by_path(kept, context.temp_allocator)
	if err != nil || len(files) == 0 {return}
	for file in files {
		if file.type != .Regular {return}
		data, read_err := os.read_entire_file(fmt.tprintf("%s/%s", kept, file.name), context.temp_allocator)
		if read_err != nil {return}
		copied := fmt.tprintf("%s/%s", root, file.name)
		if os.write_entire_file(copied, data, os.Permissions{.Read_User, .Write_User}) != nil {return}
	}
	return kept, true
}

@(private = "file")
restore_store :: proc(root, kept: string, round: int) -> bool {
	return os.rename(root, fmt.tprintf("%s.copy%d", root, round)) == nil && os.rename(kept, root) == nil
}

@(test)
a_substituted_store_is_refused_before_any_projection :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	p, made := places(t)
	if !made {return}
	w := opened_writer(t, p, context.allocator)
	if w == nil {return}
	defer writer_close(w)
	kept, swapped := substitute_store(p.root)
	if !testing.expect(t, swapped) {return}

	// The copy holds the same bytes, yet nothing of it is visited.
	pin, why := project_row(w, "alpha")
	testing.expect_value(t, why, ins.Error.Unsafe)
	testing.expect_value(t, pin, Pin{})

	// A repeated create and a changed reload.
	code, body := call(w, {op = .Create, workflow = name("report")})
	testing.expect_value(t, code, 500)
	testing.expect_value(t, body, `{"error":"storage"}`)
	changed, _ := strings.replace(PLAN, "synthetic", "changed", 1, context.temp_allocator)
	testing.expect(t, os.write_entire_file(p.definition, changed) == nil)
	live := raw_data(w.entries[0].live.source)
	code, body = call(w, {op = .Reload, generation = 1})
	testing.expect_value(t, code, 500)
	testing.expect_value(t, body, `{"error":"storage"}`)
	testing.expect(t, raw_data(w.entries[0].live.source) == live)
	testing.expect_value(t, w.entries[0].target.generation, u64(1))

	// A launch: no session, no run directory, no new generation.
	code, _ = call(w, {op = .Action, action = .Start, generation = 1})
	testing.expect_value(t, code, 200)
	code, body = call(w, {op = .Run, generation = 2})
	testing.expect_value(t, code, 500)
	testing.expect_value(t, body, `{"error":"storage"}`)
	testing.expect(t, w.entries[0].session == nil && w.entries[0].target.phase == .Open)
	testing.expect_value(t, w.entries[0].target.generation, u64(2))
	testing.expect_value(t, run_count(p.runs), 0)

	// The original store works again.
	if !testing.expect(t, restore_store(p.root, kept, 0)) {return}
	code, _ = call(w, {op = .Create, workflow = name("report")})
	testing.expect_value(t, code, 200)
	code, _ = call(w, {op = .Reload, generation = 2})
	testing.expect_value(t, code, 200)
	code, _ = call(w, {op = .Run, generation = 3})
	testing.expect_value(t, code, 202)
	drain(w)

	// A second host that meets the existing instance: the create itself and then
	// the read of its row stay with the directory selected at its start.
	other := writer_open({root = p.root, profile = "local", scope = .User, definition = p.definition, runs = p.runs}, context.allocator)
	if !testing.expect(t, other != nil) {return}
	defer writer_close(other)
	kept, swapped = substitute_store(p.root)
	if !testing.expect(t, swapped) {return}
	code, body = call(other, {op = .Create, workflow = name("report")})
	testing.expect_value(t, code, 500)
	testing.expect_value(t, body, `{"error":"storage"}`)
	testing.expect_value(t, other.used, 0)
	if !testing.expect(t, restore_store(p.root, kept, 1)) {return}
	// The definition is the changed one, the stored row is the admitted one.
	testing.expect(t, os.write_entire_file(p.definition, PLAN) == nil)
	code, _ = call(other, {op = .Create, workflow = name("report")})
	testing.expect_value(t, code, 200)
}
