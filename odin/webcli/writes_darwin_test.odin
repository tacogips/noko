#+test
#+build darwin
package webcli

// The writer over real private directories and the real instance store, with
// its descriptor boundaries replaced by recording doubles.

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import store "../runstore"
import wa "../webactions"

@(private = "file")
PLAN :: `{"format":"noko-plan-1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
Places :: struct {
	root, definition, runs: string,
}

@(private = "file")
cpath :: proc(path: string) -> cstring {
	return strings.clone_to_cstring(path, context.temp_allocator)
}

// Temporary strings live until the test returns.
@(private = "file")
places :: proc(t: ^testing.T) -> (p: Places, ok: bool) {
	resolved: [1024]u8
	base := posix.getenv("TMPDIR")
	if !testing.expect(t, base != nil && posix.realpath(base, raw_data(resolved[:])) != nil) {return}
	template: [1100]u8
	n := copy(template[:len(template) - 1], string(cstring(raw_data(resolved[:]))))
	n += copy(template[n:len(template) - 1], "/writes.XXXXXX")
	if !testing.expect(t, posix.mkdtemp(raw_data(template[:])) != nil) {return}
	dir := strings.clone(string(template[:n]), context.temp_allocator)
	p.root = strings.concatenate({dir, "/store"}, context.temp_allocator)
	p.runs = strings.concatenate({dir, "/runs"}, context.temp_allocator)
	p.definition = strings.concatenate({dir, "/plan.json"}, context.temp_allocator)
	for path in ([2]string{p.root, p.runs}) {
		if !testing.expect(t, posix.mkdir(cpath(path), {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	}
	fd := posix.open(cpath(p.definition), {.WRONLY, .CREAT, .EXCL}, posix.mode_t{.IRUSR, .IWUSR})
	if !testing.expect(t, fd >= 0) {return}
	defer posix.close(fd)
	text := PLAN
	if !testing.expect_value(t, int(posix.write(fd, raw_data(text), len(text))), len(text)) {return}
	return p, true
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
	out := make([]u8, 1536, context.temp_allocator)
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

@(private = "file")
entries :: proc(path: string) -> int {
	dir := posix.opendir(cpath(path))
	if dir == nil {return -1}
	defer posix.closedir(dir)
	count := 0
	for entry := posix.readdir(dir); entry != nil; entry = posix.readdir(dir) {
		found := string(cstring(raw_data(entry.d_name[:])))
		if found != "." && found != ".." {count += 1}
	}
	return count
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
		testing.expect_value(t, entries(p.runs), 0)
	}
	// An unchanged private root still launches, and no lock is made there.
	w.probe = real
	code, _ := call(w, {op = .Run, generation = 2})
	testing.expect_value(t, code, 202)
	testing.expect_value(t, w.entries[0].target.generation, u64(3))
	testing.expect_value(t, entries(p.runs), 1)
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
	interrupts:               int,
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
			if s.interrupts > 0 {
				s.interrupts -= 1
				return -1, .EINTR
			}
			if s.at == len(s.content) {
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

	// The end of the file exactly at the cap is valid.
	large := make([]u8, 1024 * 1024)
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
	w.io = {user = &real, inspect = real.inspect, read = grown_read}
	code, body := call(w, {op = .Reload, generation = 1})
	testing.expect_value(t, code, 500)
	testing.expect_value(t, body, `{"error":"definition_unavailable"}`)
	testing.expect_value(t, w.entries[0].target.generation, u64(1))
	testing.expect(t, raw_data(w.entries[0].live.source) == live)
	testing.expect_value(t, len(track.allocation_map), held)
	writer_close(w)
	testing.expect_value(t, len(track.allocation_map), 0)
}
