#+test
#+build darwin
package pluginexec_local

// One launch: its private input, its complete argument list, its descriptors,
// its wait and the refusal of a list that lost an executable read.

import "core:c"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import "../../specialisthost/testfds"

@(private = "file")
ECHILD :: 10

// A private folder of the world with a file holding text, open for reading.
@(private = "file")
source_of :: proc(t: ^testing.T, w: World, name: string, text: []u8) -> (posix.FD, bool) {
	path, placed := within(w.root, name)
	if !testing.expect(t, placed && create_file(path, text, 0o600)) {return -1, false}
	fd := posix.open(cstr(path), {.CLOEXEC})
	return fd, testing.expect(t, fd >= 0)
}

@(private = "file")
drain :: proc(fd: posix.FD) -> string {
	out := strings.builder_make()
	chunk: [4096]u8
	for {
		n := posix.read(fd, raw_data(chunk[:]), len(chunk))
		if n <= 0 {break}
		strings.write_bytes(&out, chunk[:n])
	}
	return strings.to_string(out)
}

@(private = "file")
state_folder :: proc(t: ^testing.T, w: World) -> (string, bool) {
	state, placed := within(w.root, "state")
	return state, testing.expect(t, placed && private_dir(state))
}

@(private = "file")
Second :: struct {
	dir:    string,
	source: posix.FD,
	fd:     posix.FD,
	status: Input_Status,
	ran:    bool,
}

// Another launch buffers its input while the first one holds an empty file.
@(private = "file")
second_launch :: proc(data: rawptr, point: Install_Point) {
	s := (^Second)(data)
	if point != .Stdin_Created || s.ran {return}
	s.ran = true
	s.fd, s.status = buffer_input(s.dir, s.source)
}

@(test)
concurrent_launches_keep_their_own_input :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	state, prepared := state_folder(t, w)
	if !prepared {return}
	SENTINEL :: "another caller's file"
	sentinel := join(state, ".stdin")
	if !testing.expect(t, create_file(sentinel, transmute([]u8)string(SENTINEL), 0o600)) {return}
	first_source := source_of(t, w, "first", transmute([]u8)string("payload of the first")) or_else -1
	second_source := source_of(t, w, "second", transmute([]u8)string("second payload")) or_else -1
	defer posix.close(first_source)
	defer posix.close(second_source)

	before, listed := testfds.take()
	if !testing.expect(t, listed) {return}
	second := Second{dir = state, source = second_source}
	faults := Faults{at = second_launch, data = &second}
	fd, status := buffer_input(state, first_source, &faults)
	if !testing.expect_value(t, status, Input_Status.Ready) {return}
	testing.expect(t, second.ran)
	testing.expect_value(t, second.status, Input_Status.Ready)
	testing.expect_value(t, drain(fd), "payload of the first")
	testing.expect_value(t, drain(second.fd), "second payload")
	posix.close(fd)
	posix.close(second.fd)
	testing.expect(t, testfds.same(before), "a descriptor stayed")
	testfds.destroy(&before)

	names, read := entry_names(state)
	testing.expect(t, read && len(names) == 1, "a private input file stayed")
	text, _, held := read_file(sentinel, 1 << 10)
	testing.expect(t, held == .Ok && string(text) == SENTINEL)
}

@(test)
standard_input_is_whole_or_refused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	state, prepared := state_folder(t, w)
	if !prepared {return}
	over := make([]u8, MAX_STDIN + 1, context.allocator)
	for &b, i in over {b = u8(i % 251)}

	exact := source_of(t, w, "exact", over[:MAX_STDIN]) or_else -1
	defer posix.close(exact)
	fd, status := buffer_input(state, exact)
	testing.expect_value(t, status, Input_Status.Ready)
	info: posix.stat_t
	testing.expect(t, posix.fstat(fd, &info) == .OK && int(info.st_size) == MAX_STDIN)
	testing.expect_value(t, hex_of(transmute([]u8)drain(fd)), hex_of(over[:MAX_STDIN]))
	posix.close(fd)

	large := source_of(t, w, "large", over) or_else -1
	defer posix.close(large)
	fd, status = buffer_input(state, large)
	testing.expect(t, status == .Too_Large && fd < 0)

	short := source_of(t, w, "short", transmute([]u8)string("0123456789")) or_else -1
	defer posix.close(short)
	faults := Faults{stdin_write = true}
	fd, status = buffer_input(state, short, &faults)
	testing.expect(t, status == .Unbuffered && fd < 0)

	// A directory cannot be read.
	directory := posix.open(cstr(state), {.DIRECTORY, .CLOEXEC})
	defer posix.close(directory)
	fd, status = buffer_input(state, directory)
	testing.expect(t, status == .Unreadable && fd < 0)

	fd, status = buffer_input(join(w.root, "missing"), short)
	testing.expect(t, status == .Unbuffered && fd < 0)

	empty := source_of(t, w, "empty", nil) or_else -1
	defer posix.close(empty)
	fd, status = buffer_input(state, empty)
	testing.expect(t, status == .Ready && fd >= 0 && drain(fd) == "")
	posix.close(fd)

	// The number of a closed source is the one the private file would take.
	vacant := posix.open(cstr(state), {.DIRECTORY, .CLOEXEC})
	if !testing.expect(t, vacant >= 0) {return}
	posix.close(vacant)
	before, listed := testfds.take()
	if !testing.expect(t, listed) {return}
	defer testfds.destroy(&before)
	fd, status = buffer_input(state, vacant)
	testing.expect(t, status == .Unreadable && fd < 0, "a closed source was read")
	testing.expect(t, testfds.same(before), "a descriptor stayed")

	closed_standard_input_runs_nothing(t)
}

// Through a command with descriptor zero closed. The runner of this package
// uses one thread, so nothing else takes the number meanwhile.
@(private = "file")
closed_standard_input_runs_nothing :: proc(t: ^testing.T) {
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	if !two_plugins(t, w) {return}
	saved := posix.dup(posix.STDIN_FILENO)
	posix.close(posix.STDIN_FILENO)
	faults := Faults{refuse_fetch = true}
	result := run_plugin({"action", "wave", "report", "--offline"}, fixture_env(w, &faults), context.temp_allocator)
	if saved >= 0 {
		posix.dup2(saved, posix.STDIN_FILENO)
		posix.close(saved)
	}
	testing.expectf(t, result.code == EXIT_FAILURE && strings.contains(result.diagnostic, "reading plugin stdin failed"), "%d %s", result.code, result.diagnostic)
	testing.expect_value(t, faults.launches, 0)
}

// A script of the world that runs body, and the file it can leave behind.
@(private = "file")
script_of :: proc(t: ^testing.T, w: World, body: string) -> (string, bool) {
	path, placed := within(w.root, "child.sh")
	text := strings.concatenate({"#!/bin/sh\n", body})
	return path, testing.expect(t, placed && create_file(path, transmute([]u8)text, 0o700))
}

// A transfer of the input that fails runs nothing.
@(test)
a_child_without_its_input_never_runs :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	script, written := script_of(t, w, ": > \"$NOKO_PLUGIN_ROOT/ran\"\n")
	if !written {return}
	ran := join(w.root, "ran")
	// No descriptor of this number is open.
	for input, i in ([2]posix.FD{1999, -1}) {
		prepared, ready := prepare_launch({script, nil, w.root, w.root, "demo", input})
		if !testing.expect(t, ready) {return}
		prepared.deadline = 30 * time.Second
		code, end, started := run_child(prepared)
		if !testing.expect(t, started) {return}
		testing.expect_value(t, end, Child_End.Exited)
		testing.expect_value(t, code, 126 if i == 0 else 0)
		testing.expect_value(t, exists(ran), i == 1)
	}
}

// What the parent does while its child is started and not yet waited for.
@(private = "file")
Live_Child :: struct {
	t:            ^testing.T,
	gate, writer: posix.FD, // the parent's copies, closed at the look
	reader, feed: posix.FD,
	looked:       bool,
}

@(private = "file")
look_at_live_child :: proc(data: rawptr, pid: posix.pid_t) {
	x := (^Live_Child)(data)
	x.looked = true
	posix.close(x.gate)
	posix.close(x.writer)
	polled := [1]posix.pollfd{{fd = x.reader, events = {.IN}}}
	byte: [1]u8
	ended := posix.poll(raw_data(polled[:]), 1, 10_000) == 1 && posix.read(x.reader, raw_data(byte[:]), 1) == 0
	testing.expect(x.t, ended, "the child held the parent's high writer")
	status: c.int
	testing.expect_value(x.t, posix.waitpid(pid, &status, {.NOHANG}), posix.pid_t(0))
	line := "go\n"
	testing.expect_value(x.t, int(posix.write(x.feed, raw_data(line), len(line))), len(line))
}

@(test)
a_plugin_child_inherits_no_high_descriptor :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	script, written := script_of(t, w, "read line\nexit 0\n")
	if !written {return}
	limit: posix.rlimit
	if !testing.expect(t, posix.getrlimit(.NOFILE, &limit) == .OK) {return}
	before := limit
	limit.rlim_cur = max(limit.rlim_cur, 2048)
	if !testing.expect(t, posix.setrlimit(.NOFILE, &limit) == .OK) {return}
	defer posix.setrlimit(.NOFILE, &before)

	watched, gate: [2]posix.FD
	if !testing.expect(t, posix.pipe(&watched) == .OK && posix.pipe(&gate) == .OK) {return}
	defer posix.close(watched[0])
	defer posix.close(gate[1])
	high := posix.FD(posix.fcntl(watched[1], .DUPFD, c.int(1500)))
	posix.close(watched[1])
	if !testing.expect(t, high >= 1500) {return}

	// The child waits on the gate, so it is alive while the reader is read.
	prepared, ready := prepare_launch({script, nil, w.root, w.root, "demo", gate[0]})
	if !testing.expect(t, ready) {return}
	x := Live_Child{t = t, gate = gate[0], writer = high, reader = watched[0], feed = gate[1]}
	prepared.observe, prepared.observe_data = look_at_live_child, &x
	prepared.deadline = 30 * time.Second
	code, end, started := run_child(prepared)
	if !testing.expect(t, started && x.looked) {return}
	testing.expect(t, end == .Exited && code == 0)
}

// Closes every listed descriptor but the one it is given, in the forked child.
@(private = "file")
refuse_one :: proc "contextless" (data: rawptr, fd: posix.FD) -> bool {
	return fd != (^posix.FD)(data)^ && posix.close(fd) == .OK
}

// A listed writer that cannot be closed refuses the child before the script,
// also when another of the same short batch was closed.
@(test)
a_plugin_child_that_cannot_close_a_descriptor_never_runs :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	script, written := script_of(t, w, ": > \"$NOKO_PLUGIN_ROOT/ran\"\n")
	if !written {return}
	ran := join(w.root, "ran")
	pipe: [2]posix.FD
	if !testing.expect(t, posix.pipe(&pipe) == .OK) {return}
	defer posix.close(pipe[0])
	defer posix.close(pipe[1])
	// The lower one is listed first and closes.
	closed := posix.FD(posix.fcntl(pipe[1], .DUPFD, c.int(100)))
	defer posix.close(closed)
	kept := posix.FD(posix.fcntl(pipe[1], .DUPFD, c.int(closed) + 1))
	defer posix.close(kept)
	if !testing.expect(t, closed >= 100 && kept > closed) {return}

	for refused in ([2]bool{true, false}) {
		prepared, ready := prepare_launch({script, nil, w.root, w.root, "demo", -1})
		if !testing.expect(t, ready) {return}
		if refused {prepared.close, prepared.close_data = refuse_one, &kept}
		prepared.deadline = 30 * time.Second
		code, end, started := run_child(prepared)
		testing.expect(t, started && end == .Exited)
		testing.expect_value(t, code, 126 if refused else 0)
		testing.expect_value(t, exists(ran), !refused)
	}
}

@(private = "file")
Step :: struct {
	got:     posix.pid_t, // 1 stands for the child
	failure: i32,
	status:  c.int,
}

@(private = "file")
Script :: struct {
	steps:        []Step,
	waits, kills: int,
}

@(private = "file")
scripted_wait :: proc(data: rawptr, pid: posix.pid_t, status: ^c.int, _: posix.Wait_Flags) -> (posix.pid_t, i32) {
	s := (^Script)(data)
	// Past the script the child is not ours, which ends any wait.
	if s.waits >= len(s.steps) {
		s.waits += 1
		return -1, ECHILD
	}
	step := s.steps[s.waits]
	s.waits += 1
	status^ = step.status
	return pid if step.got == 1 else step.got, step.failure
}

@(private = "file")
scripted_kill :: proc(data: rawptr, _: posix.pid_t) {
	(^Script)(data).kills += 1
}

@(test)
an_interrupted_wait_still_reaps :: proc(t: ^testing.T) {
	Row :: struct {
		steps:        []Step,
		deadline:     time.Duration,
		code:         int,
		end:          Child_End,
		waits, kills: int,
	}
	HOUR :: time.Hour
	// Exit 3 is 3 << 8 and SIGTERM is 15 in a wait status.
	rows := [6]Row {
		{{{0, 0, 0}, {-1, EINTR, 0}, {-1, EINTR, 0}, {1, 0, 9}}, 0, 0, .Signaled, 4, 1},
		{{{0, 0, 0}, {-1, ECHILD, 0}}, 0, 0, .Lost, 2, 1},
		{{{-1, ECHILD, 0}}, 0, 0, .Lost, 1, 0},
		{{{-1, EINTR, 0}, {1, 0, 3 << 8}}, HOUR, 3, .Exited, 2, 0},
		{{{1, 0, 15}}, HOUR, 0, .Signaled, 1, 0},
		{{{0, 0, 0}, {1, 0, 0}}, HOUR, 0, .Exited, 2, 0},
	}
	for row, i in rows {
		script := Script{steps = row.steps}
		code, end := await_child(4242, row.deadline, {&script, scripted_wait, scripted_kill})
		testing.expectf(t, code == row.code && end == row.end, "row %d: %d %v", i, code, end)
		testing.expectf(t, script.waits == row.waits && script.kills == row.kills, "row %d: %d waits, %d kills", i, script.waits, script.kills)
	}
}

@(test)
a_child_is_given_every_argument_or_nothing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	launched := Launch{"/bin/echo", {"first", "middle", "last word"}, "/tmp", "/private/root", "demo", -1}
	refused := 0
	for at := 0; at < 100; at += 1 {
		fail := Fail_At{backing = context.temp_allocator, at = at}
		prepared, ready := prepare_launch(launched, {fail_at_proc, &fail})
		if fail.hits == 0 {
			if !testing.expect(t, ready && len(prepared.argv) == 5) {return}
			for word, i in ([4]string{"/bin/echo", "first", "middle", "last word"}) {
				testing.expect_value(t, string(prepared.argv[i]), word)
			}
			testing.expect(t, prepared.argv[4] == nil && prepared.envp[5] == nil)
			testing.expect_value(t, string(prepared.envp[3]), "NOKO_PLUGIN_ROOT=/private/root")
			testing.expect_value(t, string(prepared.envp[4]), "NOKO_PLUGIN_ID=demo")
			testing.expect_value(t, string(prepared.cwd), "/tmp")
			break
		}
		refused += 1
		testing.expectf(t, !ready, "allocation %d was lost", at)
	}
	// The vector, four words, two entries and the directory.
	testing.expect_value(t, refused, 8)
	cut := launched
	cut.args = {"whole", "cu\x00t"}
	_, ready := prepare_launch(cut)
	testing.expect(t, !ready)

	fail := Fail_At{backing = context.temp_allocator, at = 0}
	faults := Faults{launch_memory = {fail_at_proc, &fail}}
	words, complete := complete_args(&faults, {"a"}, {"b", "c"})
	testing.expect(t, !complete && words == nil)
	words, complete = complete_args(nil, {"a"}, {"b", "c"})
	testing.expect(t, complete && len(words) == 3 && words[0] == "a" && words[2] == "c")
}

// Through the commands: a lost argument list is no policy verdict, acquires
// nothing and starts nothing.
@(test)
a_lost_argument_list_acquires_and_launches_nothing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	publisher: Publisher
	if !publisher_make(t, &publisher) || !write_config(t, w, &publisher) {return}
	remote := Package{"remote", "fetch"}
	index := signed_index(&publisher, {remote})
	unfetched := Fail_At{backing = context.temp_allocator, at = 0}
	auto := Faults{catalog_index = index, catalog_archive = release_archive(package_manifest(remote)), launch_memory = {fail_at_proc, &unfetched}}
	result := run_plugin({"exec", "fetch", "--", "tail"}, fixture_env(w, &auto), context.temp_allocator)
	testing.expectf(t, result.code == EXIT_FAILURE && strings.contains(result.diagnostic, ARGUMENTS_LOST), "%s", result.diagnostic)
	testing.expect(t, auto.archive_fetches == 0 && auto.launches == 0)

	if !installed(t, w) {return}
	for denied in ([2]bool{false, true}) {
		if !write_config(t, w, &publisher, denied ? "hello loud" : "") {return}
		for at := 0; at < 100; at += 1 {
			fail := Fail_At{backing = context.temp_allocator, at = at}
			faults := Faults{refuse_fetch = true, launch_memory = {fail_at_proc, &fail}}
			result = run_plugin({"exec", "hello", "--", "loud"}, fixture_env(w, &faults), context.temp_allocator)
			if fail.hits == 0 {
				// The denied sibling is refused by policy, the allowed one runs.
				testing.expectf(t, result.code == (EXIT_FAILURE if denied else 7), "%s", result.diagnostic)
				testing.expect_value(t, faults.launches, 0 if denied else 1)
				break
			}
			testing.expectf(t, result.code == EXIT_FAILURE && faults.launches == 0, "denied %v, allocation %d: %d %s", denied, at, result.code, result.diagnostic)
		}
	}
}

// The request is parsed in scoped storage: with no memory at all, a list over
// the limit is still an ordinary usage refusal.
@(test)
a_request_needs_no_allocation_to_be_parsed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	session := Session{}
	session.out = strings.builder_make()
	session.diag = strings.builder_make_len_cap(0, 4096)
	argv: [257]string
	for &word in argv {word = "x"}
	argv[0] = "exec"
	fail := Fail_At{backing = context.temp_allocator, at = 0}
	context.allocator = {fail_at_proc, &fail}
	code := plugin_request(&session, argv[:])
	testing.expect_value(t, code, EXIT_USAGE)
	testing.expect_value(t, fail.hits, 0)
}

// Two commands and one action; the second plugin is read after the first.
@(private = "file")
two_plugins :: proc(t: ^testing.T, w: World) -> bool {
	installed(t, w) or_return
	source, placed := within(w.root, "waving")
	if !testing.expect(t, placed && private_dir(source)) {return false}
	manifest := "id = \"wave\"\nname = \"Wave\"\nversion = \"1.0.0\"\n[[commands]]\nname = \"wave\"\nexecutable = \"run.sh\"\nstdin = \"stream\"\n[[actions]]\nname = \"report\"\nexecutable = \"run.sh\"\nworkflow_ids = [\"wave/report\"]\n"
	if !testing.expect(t, create_file(join(source, "noko-plugin.toml"), transmute([]u8)manifest, 0o600)) {return false}
	if !testing.expect(t, create_file(join(source, "run.sh"), transmute([]u8)string("#!/bin/sh\nexit 7\n"), 0o700)) {return false}
	result := run_node_install({"wave", "--source", source}, w.env, context.temp_allocator)
	return testing.expectf(t, result.code == EXIT_OK, "%s", result.diagnostic)
}

@(test)
a_lost_executable_read_is_not_drift :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	if !two_plugins(t, w) {return}

	Row :: struct {
		argv: []string,
		pin:  int, // which executable check is starved
		code: int,
		out:  string,
	}
	rows := [3]Row {
		{{"exec", "--list"}, 2, EXIT_OK, "hello\nwave\n"},
		{{"exec", "wave"}, 1, 7, ""},
		{{"action", "wave", "report", "--offline"}, 1, 7, ""},
	}
	// An action buffers standard input, which here is empty.
	terminal := posix.dup(posix.STDIN_FILENO)
	empty := posix.open("/dev/null", {.CLOEXEC})
	if !testing.expect(t, terminal >= 0 && empty >= 0 && posix.dup2(empty, posix.STDIN_FILENO) == posix.STDIN_FILENO) {return}
	posix.close(empty)
	defer {
		posix.dup2(terminal, posix.STDIN_FILENO)
		posix.close(terminal)
	}
	for row in rows {
		refused := 0
		for at := 1; at < 500; at += 1 {
			faults := Faults{refuse_fetch = true, lost_pin = row.pin, lost_pin_at = at}
			result := run_plugin(row.argv, fixture_env(w, &faults), context.temp_allocator)
			if faults.pin_losses == 0 {
				testing.expectf(t, result.code == row.code && result.out == row.out, "%v: %d %q %s", row.argv, result.code, result.out, result.diagnostic)
				break
			}
			refused += 1
			ok := result.code == EXIT_FAILURE && result.out == "" && faults.launches == 0 &&
				strings.contains(result.diagnostic, LOOKUP_FAILED) && !strings.contains(result.diagnostic, "skipping plugin")
			if !testing.expectf(t, ok, "%v allocation %d: %d %q %s", row.argv, at, result.code, result.out, result.diagnostic) {return}
		}
		// The path, the bytes, the index and its digests.
		testing.expect(t, refused >= 4, fmt.tprint(row.argv, refused))
	}

	// The copy of a complete list to the caller.
	fail := Fail_At{backing = context.temp_allocator, at = 0}
	result := run_plugin({"exec", "--list"}, w.env, {fail_at_proc, &fail})
	testing.expect(t, result.code == EXIT_FAILURE && result.out == "")
	destroy_result(&result)

	// Real drift still skips only its plugin.
	program := join(w.env.home, ".noko/plugins/installed/wave/run.sh")
	if !testing.expect(t, posix.unlink(cstr(program)) == .OK && create_file(program, transmute([]u8)string("#!/bin/sh\nexit 0\n"), 0o700)) {return}
	listed := run_plugin({"exec", "--list"}, w.env, context.temp_allocator)
	testing.expectf(t, listed.code == EXIT_OK && listed.out == "hello\n" && strings.contains(listed.diagnostic, "skipping plugin wave"), "%s", listed.diagnostic)
}
