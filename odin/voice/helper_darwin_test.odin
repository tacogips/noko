#+build darwin
#+test
package voice

// The helper adapter against offline shell scripts that stand in for the helper.

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(private = "file")
Script :: struct {
	dir:    string, // lifetime: the temporary allocator of the running test
	helper: Helper,
}

// A verified helper that runs body. {D} in body is the script's private directory.
@(private = "file")
script_helper :: proc(t: ^testing.T, body: string, s: ^Script) -> bool {
	base, err := os.make_directory_temp("", "voice-helper-*", context.temp_allocator)
	if !testing.expect(t, err == nil) {return false}
	real: Path
	if !testing.expect(t, path_resolve(strings.clone_to_cstring(base, context.temp_allocator), &real)) {return false}
	s.dir = strings.clone(path_string(&real), context.temp_allocator)
	name := under(s.dir, "helper")
	filled, _ := strings.replace_all(body, "{D}", s.dir, context.temp_allocator)
	content := strings.concatenate({"#!/bin/sh\n", filled}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(name, transmute([]u8)content) == nil) {return false}
	if !testing.expect(t, posix.chmod(strings.clone_to_cstring(name, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return false}
	st: posix.stat_t
	if !testing.expect(t, path_set(&s.helper.path, name)) {return false}
	if !testing.expect(t, posix.lstat(path_c(&s.helper.path), &st) == .OK) {return false}
	s.helper.id = identity_of(&st)
	return true
}

@(private = "file")
under :: proc(dir, name: string) -> string {
	return strings.concatenate({dir, "/", name}, context.temp_allocator)
}

@(private = "file")
present :: proc(path: string) -> bool {
	st: posix.stat_t
	return posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK
}

@(private = "file")
launch :: proc(t: ^testing.T, s: ^Script, p: ^Process) -> bool {
	argv: Argv
	if !testing.expect(t, helper_argv(&argv, path_c(&s.helper.path), Request{op = .Devices})) {return false}
	return testing.expect_value(t, spawn_helper(&s.helper, &argv, p), "")
}

// A complete record of one process id that may be probed: not 0, 1 or beyond
// the largest the system hands out.
@(private = "file")
member_of :: proc(record: string) -> (i32, bool) {
	pid, ok := strconv.parse_int(record, 10)
	if !ok || pid <= 1 || pid > 99_999 {return 0, false}
	return i32(pid), true
}

// Reads `lines` whole lines from the helper and returns the one that is a pid.
@(private = "file")
read_member :: proc(t: ^testing.T, p: ^Process, lines: int) -> (i32, bool) {
	buf: [64]u8
	used := 0
	deadline := deadline_after(20_000)
	for used < len(buf) && strings.count(string(buf[:used]), "\n") < lines {
		n, result := read_stdout(p, buf[used:], deadline)
		if result != .Data {break}
		used += n
	}
	rest := string(buf[:used])
	complete := strings.count(rest, "\n") >= lines
	for line in strings.split_lines_iterator(&rest) {
		if pid, ok := member_of(line); ok && complete {return pid, true}
	}
	testing.expectf(t, false, "the helper named no member: %q", string(buf[:used]))
	return 0, false
}

// True once no process has this pid.
@(private = "file")
gone :: proc(pid: i32) -> bool {
	for _ in 0 ..< 500 {
		if c_kill(pid, 0) != 0 && posix.errno() == .ESRCH {return true}
		time.sleep(10 * time.Millisecond)
	}
	return false
}

// Stream, detector segment and pre-roll ring: each failure ends before a launch.
@(test)
setup_allocation_faults_launch_nothing :: proc(t: ^testing.T) {
	s: Script
	if !script_helper(t, ": > '{D}/spawned'\nexit 3\n", &s) {return}
	req := Request{op = .Listen, inbox = under(s.dir, "inbox"), voice_processing = true, config = default_config()}
	for granted in 0 ..< 3 {
		l := Limited{backing = context.allocator, left = granted}
		code: int
		{
			context.allocator = mem.Allocator{limited_proc, &l}
			code = run_helper(&s.helper, req)
		}
		testing.expect_value(t, code, 1)
		testing.expect(t, !present(under(s.dir, "spawned")), "launched without memory")
		testing.expect(t, !present(req.inbox))
		testing.expect_value(t, l.left, 0)
		testing.expect_value(t, l.live, 0)
		testing.expect_value(t, l.mismatched, 0)
	}
}

@(test)
healthy_launches_get_the_exact_arguments :: proc(t: ^testing.T) {
	verification_cleanup_rows(t)
	failed_real_close_is_consumed(t)
	launch_cleanup_rows(t)
	s: Script
	body := `printf '%s\n' "$0" "$@" > '{D}/argv'
case $1 in
devices) printf '[]' ;;
*) printf '%s\n' '{"protocol":1,"sampleRate":16000,"channels":1,"format":"s16le"}' ;;
esac
`
	if !script_helper(t, body, &s) {return}
	helper := path_string(&s.helper.path)
	Case :: struct {
		req:  Request,
		want: string,
	}
	capture := Request{op = .Listen, inbox = under(s.dir, "inbox"), voice_processing = true, config = default_config()}
	with_device := capture
	with_device.device, with_device.has_device, with_device.voice_processing = "mic 1", true, false
	for c in ([]Case{
		{Request{op = .Devices}, "devices\n"},
		{capture, "capture\n--voice-processing\ntrue\n"},
		{with_device, "capture\n--device\nmic 1\n--voice-processing\nfalse\n"},
	}) {
		testing.expect_value(t, run_helper(&s.helper, c.req), 0)
		got, err := os.read_entire_file(under(s.dir, "argv"), context.temp_allocator)
		testing.expect(t, err == nil)
		testing.expect_value(t, string(got), strings.concatenate({helper, "\n", c.want}, context.temp_allocator))
		testing.expect(t, !present(capture.inbox))
	}
}

// The leader is gone before cleanup and a member that ignores TERM holds the
// pipes. The leader stays unreaped until the group has had its last signal.
@(test)
early_leader_exit_leaves_no_group_member :: proc(t: ^testing.T) {
	s: Script
	if !script_helper(t, "trap '' TERM\n/bin/sleep 60 &\necho $!\nexit 0\n", &s) {return}
	p: Process
	if !launch(t, &s, &p) {return}
	defer close_helper(&p)
	member, named := read_member(t, &p, 1)
	if !named {return}
	testing.expect(t, wait_exit(&p, deadline_after(20_000), .Stop_First) == .Exited)
	testing.expect(t, leader_state(&p) == .Exited && !p.own.reaped, "observing the exit reaped the leader")
	testing.expect(t, c_kill(member, 0) == 0)
	testing.expect(t, close_helper(&p))
	testing.expect(t, p.own.reaped && !p.own.stdout_open && !p.own.stderr_open)
	testing.expect_value(t, p.status, 0)
	testing.expect(t, gone(member), "a group member survived")
	// Released once: nothing is owed, waited for or signalled again.
	testing.expect(t, release_plan(p.own) == bit_set[Release]{})
	testing.expect(t, end_helper(&p))
	testing.expect(t, close_helper(&p))
}

// The leader dies on TERM and the member ignores it.
@(test)
a_member_that_ignores_term_is_killed :: proc(t: ^testing.T) {
	s: Script
	body := "/bin/sh -c 'trap \"\" TERM; echo ready; exec /bin/sleep 60' &\necho $!\nwait\n"
	if !script_helper(t, body, &s) {return}
	p: Process
	if !launch(t, &s, &p) {return}
	defer close_helper(&p)
	member, named := read_member(t, &p, 2)
	if !named {return}
	testing.expect(t, close_helper(&p))
	testing.expect(t, p.own.reaped && !p.own.stdout_open && !p.own.stderr_open)
	testing.expect(t, posix.WIFSIGNALED(p.status) && posix.WTERMSIG(p.status) == .SIGTERM)
	testing.expect(t, gone(member), "a group member survived")
}

// Stands still until the script says it is set up, then moves one step per look.
// A script that never gets there expires the clock after a real time limit.
@(private = "file")
Clock :: struct {
	started: cstring, // lifetime: the temporary allocator of the running test
	ticks:   u64,
	give_up: u64,
}

@(private = "file")
scripted_now :: proc(data: rawptr) -> u64 {
	c := (^Clock)(data)
	if now_ms() > c.give_up {return max(u64)}
	st: posix.stat_t
	if posix.stat(c.started, &st) != .OK {return 0}
	c.ticks += 1
	return c.ticks
}

@(test)
inventory_budget_bounds_every_script :: proc(t: ^testing.T) {
	Case :: struct {
		body, output, reason: string,
		member:               bool,
	}
	TIMED_OUT :: "voice device list timed out"
	for c in ([]Case{
		{": > '{D}/started'\nexec /bin/sleep 60\n", "", TIMED_OUT, false},
		{"printf '['\n: > '{D}/started'\nexec /bin/sleep 60\n", "", TIMED_OUT, false},
		{": > '{D}/started'\nwhile :; do printf ' '; /bin/sleep 0.02; done\n", "", TIMED_OUT, false},
		{": > '{D}/started'\nwhile :; do echo e >&2; /bin/sleep 0.02; done\n", "", TIMED_OUT, false},
		// A complete list whose writer a child inherited never ends.
		{"/bin/sleep 60 &\necho $! > '{D}/member'\nprintf '[]'\n: > '{D}/started'\nexit 0\n", "", TIMED_OUT, true},
		// The stream ends but the helper does not exit.
		{"printf '[]'\nexec >&-\n: > '{D}/started'\nexec /bin/sleep 60\n", "", "voice helper did not exit", false},
		// Within the budget: the clock never starts.
		{"printf '[]'\n", "\n", "", false},
	}) {
		s: Script
		if !script_helper(t, c.body, &s) {return}
		p: Process
		if !launch(t, &s, &p) {return}
		defer close_helper(&p)
		clock := Clock{
			started = strings.clone_to_cstring(under(s.dir, "started"), context.temp_allocator),
			give_up = now_ms() + 60_000,
		}
		output, reason := run_devices(&p, Deadline{now = scripted_now, data = &clock, at = 20, limited = true})
		testing.expectf(t, output == c.output && reason == c.reason, "%q: %q %q", c.body, output, reason)
		if len(output) > 0 {delete(output)}
		testing.expect(t, close_helper(&p))
		testing.expect(t, p.own.reaped && !p.own.stdout_open && !p.own.stderr_open)
		if c.member {
			text, err := os.read_entire_file(under(s.dir, "member"), context.temp_allocator)
			testing.expect(t, err == nil)
			pid, ok := member_of(strings.trim_space(string(text)))
			testing.expect(t, strings.has_suffix(string(text), "\n") && ok && gone(pid), "the inherited writer survived")
		}
	}
}

// A clock that jumps when a chosen observation is made, and leader observations
// that report nothing for a while.
@(private = "file")
Timed :: struct {
	now, give_up:    u64,
	eof_at, exit_at: u64, // the clock jumps here on that observation; 0 leaves it
	interrupts:      int, // leader observations that report nothing
	step:            u64, // how far each of those moves the clock
	cancel_after:    int, // cancel on this interrupted observation, 0 never
	looks, reaps:    int,
}

@(private = "file")
timed_now :: proc(data: rawptr) -> u64 {
	c := (^Timed)(data)
	return now_ms() > c.give_up ? max(u64) : c.now
}

@(private = "file")
timed_read :: proc(data: rawptr, n: ^int, _: ^posix.Errno) {
	c := (^Timed)(data)
	if n^ == 0 && c.eof_at > 0 {c.now = c.eof_at}
}

@(private = "file")
timed_observe :: proc(data: rawptr, pid: i32) -> Leader {
	c := (^Timed)(data)
	if c.interrupts > 0 {
		c.interrupts -= 1
		c.looks += 1
		c.now += c.step
		if c.looks == c.cancel_after {intrinsics.atomic_store(&cancel_flag, 1)}
		return .Interrupted
	}
	state := observe_child(pid)
	if state == .Exited && c.exit_at > 0 {c.now = c.exit_at}
	return state
}

@(private = "file")
timed_collect :: proc(data: rawptr, pid: i32, status: ^i32) -> Collected {
	got := c_waitpid(pid, status, WNOHANG)
	if got == pid {
		(^Timed)(data).reaps += 1
		return .Reaped
	}
	return got == 0 ? .Pending : .Lost
}

@(test)
inventory_budget_holds_at_the_last_observation :: proc(t: ^testing.T) {
	inventory_cleanup_rows(t)
	Case :: struct {
		script:         Timed,
		output, reason: string,
	}
	TIMED_OUT :: "voice device list timed out"
	NO_EXIT :: "voice helper did not exit"
	s: Script
	if !script_helper(t, "printf '[]'\n", &s) {return}
	defer intrinsics.atomic_store(&cancel_flag, 0)
	for c, i in ([]Case{
		{{eof_at = 10_005}, "", TIMED_OUT},
		{{eof_at = 10_000}, "", TIMED_OUT},
		{{exit_at = 10_005}, "", NO_EXIT},
		{{exit_at = 10_000}, "", NO_EXIT},
		{{eof_at = 9_999, exit_at = 9_999}, "\n", ""},
		{{interrupts = 40, step = 1000}, "", NO_EXIT},
		{{interrupts = 40, cancel_after = 3}, "", "cancelled"},
	}) {
		intrinsics.atomic_store(&cancel_flag, 0)
		p: Process
		if !launch(t, &s, &p) {return}
		defer close_helper(&p)
		clock := c.script
		clock.give_up = now_ms() + 60_000
		p.ops = Child_Ops{data = &clock, observe = timed_observe, collect = timed_collect, read = timed_read}
		output, reason := run_devices(&p, Deadline{now = timed_now, data = &clock, at = 10_000, limited = true})
		testing.expectf(t, output == c.output && reason == c.reason, "row %d: %q %q", i, output, reason)
		if len(output) > 0 {delete(output)}
		testing.expect(t, close_helper(&p))
		testing.expect(t, p.own.reaped && !p.own.stdout_open && !p.own.stderr_open)
		testing.expect(t, close_helper(&p))
		testing.expect_value(t, clock.reaps, 1)
	}
}

// A child that is scripted throughout: no process exists and nothing is
// signalled for real.
@(private = "file")
Scripted :: struct {
	states:   []Leader, // observations in order; the last one repeats
	observed: int,
	collects: Collected,
	status:   i32, // the wait status a collection reports
	targets:  [8]i32,
	signals:  [8]i32,
	sent:     int,
	reaps:    int,
}

@(private = "file")
scripted_observe :: proc(data: rawptr, _: i32) -> Leader {
	c := (^Scripted)(data)
	state := c.states[min(c.observed, len(c.states) - 1)]
	c.observed += 1
	return state
}

@(private = "file")
scripted_signal :: proc(data: rawptr, target, sig: i32) {
	c := (^Scripted)(data)
	if c.sent < len(c.signals) {c.targets[c.sent], c.signals[c.sent] = target, sig}
	c.sent += 1
}

@(private = "file")
scripted_collect :: proc(data: rawptr, _: i32, status: ^i32) -> Collected {
	c := (^Scripted)(data)
	status^ = c.status
	c.reaps += 1
	return c.collects
}

@(private = "file")
FAKE_PID :: i32(99_999)

@(private = "file")
closed :: proc(fd: i32) -> bool {
	return posix.fcntl(posix.FD(fd), .GETFD) == -1
}

// Once the leader is no longer our child, at whichever step that is learned,
// nothing more is signalled, no status is invented and both pipes close.
@(test)
a_lost_leader_is_never_signalled_again :: proc(t: ^testing.T) {
	Case :: struct {
		name:          string,
		states:        []Leader,
		close_stderr:  bool, // the diagnostics end before teardown
		wait_first:    bool,
		collects:      Collected,
		sent, reaps:   int,
	}
	for c in ([]Case{
		{"before TERM", {.Running, .Lost}, false, false, .Reaped, 0, 0},
		{"during grace", {.Running, .Running, .Lost}, false, false, .Reaped, 1, 0},
		{"before KILL", {.Exited, .Exited, .Lost}, true, false, .Reaped, 0, 0},
		{"at the reap", {.Exited}, true, false, .Lost, 2, 1},
		{"while waiting for the exit", {.Running, .Lost}, false, true, .Reaped, 0, 0},
	}) {
		out, errs: [2]i32
		if !testing.expect(t, c_pipe(&out) == 0) {return}
		if !testing.expect(t, c_pipe(&errs) == 0) {
			c_close(out[0])
			c_close(out[1])
			return
		}
		defer c_close(out[1])
		if c.close_stderr {
			c_close(errs[1])
		}
		defer if !c.close_stderr {c_close(errs[1])}
		child := Scripted{states = c.states, collects = c.collects}
		p := Process{
			pid = FAKE_PID,
			out = out[0],
			errs = errs[0],
			own = {spawned = true, stdout_open = true, stderr_open = true},
			ops = {data = &child, observe = scripted_observe, signal = scripted_signal, collect = scripted_collect},
		}
		if c.wait_first {testing.expect_value(t, wait_exit(&p, Deadline{}, .Stop_First), Wait.Lost)}
		testing.expectf(t, !close_helper(&p), "%s: reported a reap", c.name)
		testing.expectf(t, child.sent == c.sent && child.reaps == c.reaps, "%s: %d signals, %d reaps", c.name, child.sent, child.reaps)
		if c.sent == 1 {testing.expect(t, child.targets[0] == -FAKE_PID && child.signals[0] == SIGTERM)}
		testing.expect(t, p.lost && !p.own.reaped && !p.own.stdout_open && !p.own.stderr_open)
		testing.expect_value(t, p.status, 0)
		testing.expect(t, closed(out[0]) && closed(errs[0]))
		observed := child.observed
		testing.expect(t, !close_helper(&p))
		testing.expect(t, !end_helper(&p))
		testing.expect_value(t, child.sent, c.sent)
		testing.expect_value(t, child.reaps, c.reaps)
		testing.expect_value(t, child.observed, observed)
	}
}

// Receive growth, decoding and the result: each failure refuses the whole list.
@(test)
receive_allocation_faults_refuse_the_inventory :: proc(t: ^testing.T) {
	s: Script
	body := `printf '[{"uid":"u","name":"n","default":true}%6000s]' ''` + "\n"
	if !script_helper(t, body, &s) {return}
	succeeded := false
	for granted in 0 ..< 100 {
		p: Process
		if !launch(t, &s, &p) {return}
		defer close_helper(&p)
		l := Limited{backing = context.allocator, left = granted}
		done := false
		{
			context.allocator = mem.Allocator{limited_proc, &l}
			output, reason := run_devices(&p, Deadline{})
			if reason == "" {
				testing.expect_value(t, output, "{\"isDefault\":true,\"name\":\"n\",\"uid\":\"u\"}\n")
				delete(output)
				done = true
			} else {
				testing.expect_value(t, output, "")
				if granted == 0 {testing.expect_value(t, reason, "out of memory")}
			}
		}
		testing.expect(t, close_helper(&p))
		testing.expect_value(t, l.live, 0)
		testing.expect_value(t, l.mismatched, 0)
		if done {
			succeeded = true
			break
		}
	}
	testing.expect(t, succeeded)
}

@(private = "file")
Lines :: struct {
	text:  [2][2048]u8,
	len:   [2]int,
	count: int,
}

@(private = "file")
record_line :: proc(data: rawptr, line: string) -> bool {
	r := (^Lines)(data)
	if r.count >= len(r.text) || len(line) > len(r.text[0]) {return false}
	r.len[r.count] = copy(r.text[r.count][:], line)
	r.count += 1
	return true
}

// Every segment name. False unless the directory was listed completely and each
// name was kept.
@(private = "file")
segments :: proc(dir: string) -> (names: [dynamic]string, ok: bool) {
	made: mem.Allocator_Error
	names, made = make([dynamic]string, context.temp_allocator)
	if made != nil {return}
	listing := posix.opendir(strings.clone_to_cstring(dir, context.temp_allocator))
	if listing == nil {return}
	ok = true
	for ok {
		posix.errno(posix.Errno.NONE)
		item := posix.readdir(listing)
		if item == nil {
			ok = posix.errno() == .NONE
			break
		}
		name := string(cstring(&item.d_name[0]))
		if !strings.has_suffix(name, ".wav") {continue}
		kept, clone_err := strings.clone(name, context.temp_allocator)
		_, append_err := append(&names, kept)
		ok = clone_err == nil && append_err == nil
	}
	if posix.closedir(listing) != .OK {ok = false}
	return
}

// Fails the chosen inbox step.
@(private = "file")
fail_step :: proc(data: rawptr, step: Inbox_Step, _: i32, name: cstring) -> posix.Errno {
	if step != (^Inbox_Step)(data)^ {return .NONE}
	return step != .Entry_Read || name == nil ? .EIO : .NONE
}

// A commit whose writer or listing fails announces nothing.
@(test)
failed_commits_announce_nothing :: proc(t: ^testing.T) {
	root: Script
	if !script_helper(t, "exit 0\n", &root) {return}
	PUBLISHED :: "inbox failed after publication, committed files may remain"
	Case :: struct {
		step:   Inbox_Step,
		reason: string,
		files:  int, // after the failed commit, with one old segment before it
	}
	for c, i in ([]Case{
		{.Writer_Close, "inbox write failed", 1},
		{.Entry_Read, PUBLISHED, 2},
		{.Listing_Close, PUBLISHED, 2},
	}) {
		inbox := fmt.tprintf("%s/announce-%d", root.dir, i)
		old: Path
		box := Inbox{path = inbox, retention = Retention{max_age_ns = 3600 * 1_000_000_000, max_count = 1}}
		testing.expect_value(t, inbox_commit(&box, "voice-0-0.wav", {1}, &old), Inbox_Error.None)
		step := c.step
		box.probe, box.data = fail_step, &step
		lines: Lines
		pub := Publisher{box = box, emit = record_line, data = &lines}
		pcm := [1]i16{1}
		testing.expect(t, !publish_sink(&pub, pcm[:]))
		testing.expect_value(t, pub.reason, c.reason)
		testing.expect_value(t, lines.count, 0)
		names, listed := segments(inbox)
		testing.expect(t, listed)
		testing.expect_value(t, len(names), c.files)
		testing.expect(t, present(path_string(&old)))
	}
}

// Three windows split twice at 240 samples. A failure after a commit keeps that
// one unannounced segment, announces nothing partial and commits nothing more.
@(test)
announcement_faults_keep_one_committed_segment :: proc(t: ^testing.T) {
	root: Script
	if !script_helper(t, "exit 0\n", &root) {return}
	pcm: [3 * WINDOW]i16
	for &x in pcm {x = min(i16)}
	succeeded := false
	for granted in 0 ..< 100 {
		tail := fmt.tprintf("d-%d-%s", granted, "0123456789012345678901234567890123456789")
		inbox := fmt.tprintf("%s/q\"uo\\te\n%s", root.dir, tail)
		prefix := fmt.tprintf(`{{"durationMs":15,"path":"%s/q\"uo\\te\n%s/`, root.dir, tail)
		lines: Lines
		pub := Publisher{box = Inbox{path = inbox, retention = retention_of(0)}, emit = record_line, data = &lines}
		d: Detector
		if !testing.expect(t, detector_init(&d, Config{threshold_db = -45, max_ms = 15})) {return}
		defer detector_destroy(&d)
		l := Limited{backing = context.allocator, left = granted}
		ok: bool
		{
			context.allocator = mem.Allocator{limited_proc, &l}
			ok = detector_push(&d, pcm[:], publish_sink, &pub)
		}
		names, listed := segments(inbox)
		testing.expect(t, listed)
		testing.expect_value(t, l.live, 0)
		testing.expect_value(t, l.mismatched, 0)
		testing.expect_value(t, int(pub.sequence), len(names))
		for i in 0 ..< lines.count {
			line := string(lines.text[i][:lines.len[i]])
			exact := false
			for name in names {
				if line == strings.concatenate({prefix, name, `","peakDb":0.0}`, "\n"}, context.temp_allocator) {exact = true}
			}
			testing.expectf(t, exact, "%q", line)
		}
		if ok {
			testing.expect(t, granted > 0, "announced without memory")
			testing.expect_value(t, len(names), 2)
			testing.expect_value(t, lines.count, 2)
			succeeded = true
			break
		}
		testing.expect_value(t, len(names), lines.count + 1)
		// Unlimited retention allocates nothing, so every failure is the line's.
		testing.expect_value(t, pub.reason, "writing the result failed after publication, committed files remain")
	}
	testing.expect(t, succeeded)
}

// Where in a capture the cancellation flag is raised.
@(private = "file")
Raise :: enum u8 {
	At_Exit, // as the leader's exit is observed
	At_End, // as the read returns the end of the stream
	At_Error, // as the read fails with EIO
	At_Live_Data, // as a later chunk arrives from a running helper
	At_Lost, // as the leader turns out to be lost
	At_Expiry, // as the exit wait runs out of time
	Never,
}

// One scripted capture: the hooks share the child's counters, so `child` is first.
@(private = "file")
Race :: struct {
	child:  Scripted,
	at:     Raise,
	writer: i32, // the open end of stdout, -1 once closed
	reads:  int,
	fired:  bool,
}

@(private = "file")
raise_cancel :: proc(r: ^Race) {
	r.fired = true
	intrinsics.atomic_store(&cancel_flag, 1)
}

@(private = "file")
race_read :: proc(data: rawptr, n: ^int, failure: ^posix.Errno) {
	r := (^Race)(data)
	r.reads += 1
	switch {
	case r.at == .At_End && n^ == 0: raise_cancel(r)
	case r.at == .At_Error && r.reads == 2:
		n^, failure^ = -1, .EIO
		raise_cancel(r)
	case r.at == .At_Live_Data && r.reads == 1:
		// One byte of the next prefix makes a second, still live, read.
		byte := [1]u8{2}
		_ = write_all(r.writer, byte[:])
	case r.at == .At_Live_Data && r.reads == 2: raise_cancel(r)
	}
}

@(private = "file")
race_observe :: proc(data: rawptr, pid: i32) -> Leader {
	r := (^Race)(data)
	first := r.child.observed == 0
	state := scripted_observe(&r.child, pid)
	#partial switch r.at {
	case .At_Exit, .At_Lost:
		if first {raise_cancel(r)}
	case .At_Expiry:
		if first {
			// Outlast the exit wait, so that this look finds it expired.
			time.sleep(time.Duration(GRACE_MS + 100) * time.Millisecond)
			raise_cancel(r)
		}
	}
	return state
}

// The real stream, detector and private inbox. One 640 byte frame of speech is
// delivered and left unfinished, so any flush publishes exactly 320 samples.
@(test)
a_failure_seen_before_cancellation_publishes_nothing :: proc(t: ^testing.T) {
	HEADER :: `{"protocol":1,"sampleRate":16000,"channels":1,"format":"s16le"}` + "\n"
	capture_cleanup_rows(t, HEADER)
	root: Script
	if !script_helper(t, "exit 0\n", &root) {return}
	FAILED :: "voice helper failed"
	TRUNCATED :: "truncated voice frame"
	Case :: struct {
		at:           Raise,
		tail:         []u8, // after the whole frame
		keep_open:    bool,
		states:       []Leader,
		status:       i32,
		reason:       string,
		signals:      int,
		reaps:        int,
	}
	defer intrinsics.atomic_store(&cancel_flag, 0)
	for c, i in ([]Case{
		{.At_Exit, {}, false, {.Exited}, 4 << 8, FAILED, 2, 1},
		{.At_End, {2}, false, {.Exited}, 0, TRUNCATED, 2, 1},
		{.At_End, {4, 0, 0, 0, 1, 2}, false, {.Exited}, 0, TRUNCATED, 2, 1},
		{.At_Error, {}, false, {.Exited}, 0, "cannot read the voice helper", 2, 1},
		{.At_Lost, {}, false, {.Lost}, 0, FAILED, 0, 0},
		{.At_Expiry, {}, false, {.Running, .Exited}, 0, FAILED, 2, 1},
		{.Never, {}, false, {.Exited}, 0, "", 2, 1},
		{.At_Live_Data, {}, true, {.Exited}, 0, "", 2, 1},
	}) {
		intrinsics.atomic_store(&cancel_flag, 0)
		out, errs: [2]i32
		if !testing.expect(t, c_pipe(&out) == 0) {return}
		if !testing.expect(t, c_pipe(&errs) == 0) {
			c_close(out[0])
			c_close(out[1])
			return
		}
		c_close(errs[1])
		wire: [1024]u8
		used := copy(wire[:], HEADER)
		used += copy(wire[used:], []u8{0x80, 0x02, 0, 0}) // 640 bytes
		for _ in 0 ..< 320 {used += copy(wire[used:], []u8{0xe8, 0x03})} // 1000
		used += copy(wire[used:], c.tail)
		testing.expect(t, write_all(out[1], wire[:used]))
		race := Race{child = {states = c.states, collects = .Reaped, status = c.status}, at = c.at, writer = out[1]}
		if !c.keep_open {
			c_close(out[1])
			race.writer = -1
		}
		defer if race.writer >= 0 {c_close(race.writer)}
		p := Process{
			pid = FAKE_PID,
			out = out[0],
			errs = errs[0],
			own = {spawned = true, stdout_open = true, stderr_open = true},
			ops = {data = &race, observe = race_observe, signal = scripted_signal, collect = scripted_collect, read = race_read},
		}
		defer close_helper(&p)

		inbox := fmt.tprintf("%s/race-%d", root.dir, i)
		box := Inbox{path = inbox, retention = Retention{max_age_ns = 3600 * 1_000_000_000, max_count = 1}}
		old: Path
		if !testing.expect_value(t, inbox_commit(&box, "voice-0-0.wav", {7}, &old), Inbox_Error.None) {return}
		before, before_err := os.read_entire_file(path_string(&old), context.temp_allocator)
		if !testing.expect(t, before_err == nil) {return}
		lines: Lines
		pub := Publisher{box = box, emit = record_line, data = &lines}
		stream: Stream
		if !testing.expect(t, stream_init(&stream)) {return}
		defer stream_destroy(&stream)
		detector: Detector
		if !testing.expect(t, detector_init(&detector, Config{threshold_db = -45, min_speech_ms = 10, silence_ms = 10, max_ms = 2000})) {return}
		defer detector_destroy(&detector)

		reason := run_capture(&p, &stream, &detector, &pub)
		testing.expectf(t, reason == c.reason, "row %d: %q", i, reason)
		testing.expectf(t, race.fired == (c.at != .Never), "row %d: the cancellation point was not reached", i)
		intrinsics.atomic_store(&cancel_flag, 0)

		lost := c.at == .At_Lost
		testing.expect_value(t, close_helper(&p), !lost)
		testing.expect(t, !p.own.stdout_open && !p.own.stderr_open && closed(out[0]) && closed(errs[0]))
		observed := race.child.observed
		testing.expect_value(t, close_helper(&p), !lost)
		testing.expect_value(t, race.child.observed, observed)
		testing.expectf(t, race.child.sent == c.signals && race.child.reaps == c.reaps, "row %d: %d signals, %d reaps", i, race.child.sent, race.child.reaps)

		names, listed := segments(inbox)
		testing.expect(t, listed)
		testing.expectf(t, len(names) == 1, "row %d: %d segments", i, len(names))
		if c.reason != "" {
			testing.expect_value(t, pub.sequence, u64(0))
			testing.expect_value(t, lines.count, 0)
			after, after_err := os.read_entire_file(path_string(&old), context.temp_allocator)
			testing.expect(t, after_err == nil && string(after) == string(before), "the older segment changed")
		} else {
			// One publication of 320 samples, which retention made the only file.
			testing.expect_value(t, pub.sequence, u64(1))
			testing.expect_value(t, lines.count, 1)
			testing.expect(t, !present(path_string(&old)))
			if len(names) == 1 {
				wav, wav_err := os.read_entire_file(under(inbox, names[0]), context.temp_allocator)
				testing.expect(t, wav_err == nil && len(wav) == 44 + 640)
			}
		}
	}
}

@(private = "file")
CLOSE_FAILURE :: "voice helper close failed"

@(private = "file")
SHUTDOWN_FAILURE :: "voice helper shutdown failed"

@(private = "file")
ANNOUNCEMENT_FAILURE :: "writing the result failed after publication, committed files remain"

@(private = "file")
Close_Event :: struct {
	site: Close_Site,
	fd: i32,
	was_closed: bool,
}

@(private = "file")
Cleanup_Probe :: struct {
	faults: bit_set[Close_Site],
	events: [8]Close_Event,
	count, hits: int,
	waits, reaps, signals, looks: int,
	pid: i32,
	fake: bool,
	status: i32,
	attempts: int,
	lines: Lines,
	refuse: bool,
	process: ^Process,
	released_at_emit: bool,
	samples_at_emit: [2]int,
	unverified: ^Helper,
	published_at_close: bool,
	race: Race,
	now, final_ms, give_up: u64,
	stop, final_stop, late: bool,
	late_stops, late_clocks, closes_at_stop, closes_at_clock, reaps_at_out_close: int,
	render: ^Render_Tracking,
}

// All hooks are synchronous. The case frame owns the probe and everything it
// borrows until the last cleanup and emit have returned.
@(private = "file")
cleanup_after_close :: proc(data: rawptr, site: Close_Site, fd: i32) -> bool {
	r := (^Cleanup_Probe)(data)
	if r.count < len(r.events) {
		was_closed := fd > 2 && closed(fd) && posix.errno() == .EBADF
		r.events[r.count] = {site, fd, was_closed}
	}
	r.count += 1
	if r.unverified != nil && r.unverified.id != (Identity{}) {r.published_at_close = true}
	if site == .Out_Read {
		r.reaps_at_out_close = r.reaps
		r.late = true
		r.now, r.stop = r.final_ms, r.final_stop
		if r.render != nil && r.render.limited.live == 1 {
			for block in r.render.limited.blocks {
				if block.ptr != nil && block.size == r.render.wanted_size {
					r.render.result = block.ptr
				}
			}
		}
	}
	inject := site in r.faults
	if inject {r.hits += 1}
	return inject
}

@(private = "file")
cleanup_observe :: proc(data: rawptr, pid: i32) -> Leader {
	r := (^Cleanup_Probe)(data)
	r.looks += 1
	r.pid = pid
	if r.fake {return .Exited}
	return observe_child(pid)
}

@(private = "file")
cleanup_signal :: proc(data: rawptr, target, sig: i32) {
	r := (^Cleanup_Probe)(data)
	r.signals += 1
	// Only forward signals for the actual leader just observed and its group.
	if !r.fake && r.pid > 1 && (target == r.pid || target == -r.pid) {
		_ = c_kill(target, sig)
	}
}

@(private = "file")
cleanup_collect :: proc(data: rawptr, pid: i32, status: ^i32) -> Collected {
	r := (^Cleanup_Probe)(data)
	r.waits += 1
	if r.fake {
		status^ = r.status
	} else {
		if pid <= 1 || pid != r.pid {return .Lost}
		got := c_waitpid(pid, status, WNOHANG)
		if got == 0 {return .Pending}
		if got != pid {return got < 0 && posix.errno() == .EINTR ? .Interrupted : .Lost}
	}
	r.reaps += 1
	return .Reaped
}

@(private = "file")
cleanup_emit :: proc(data: rawptr, line: string) -> bool {
	r := (^Cleanup_Probe)(data)
	r.attempts += 1
	r.samples_at_emit = {r.late_stops, r.late_clocks}
	if r.process != nil {
		p := r.process
		r.released_at_emit = p.out == -1 && p.errs == -1 && card(release_plan(p.own)) == 0 && p.own.reaped
	}
	return record_line(&r.lines, line) && !r.refuse
}

@(private = "file")
cleanup_ops :: proc(r: ^Cleanup_Probe) -> Child_Ops {
	return {data = r, after_close = cleanup_after_close, emit = cleanup_emit,
		observe = cleanup_observe, signal = cleanup_signal, collect = cleanup_collect}
}

@(private = "file")
expect_cleanup_closes :: proc(t: ^testing.T, r: ^Cleanup_Probe, sites: bit_set[Close_Site]) {
	seen: bit_set[Close_Site]
	testing.expect_value(t, r.hits, card(r.faults))
	for e, i in r.events[:min(r.count, len(r.events))] {
		testing.expectf(t, !(e.site in seen) && e.was_closed, "close event %d: %v fd %d", i, e.site, e.fd)
		seen += {e.site}
	}
	testing.expect_value(t, r.count, card(sites))
	testing.expect_value(t, seen, sites)
}

@(private = "file")
expect_released :: proc(t: ^testing.T, p: ^Process, r: ^Cleanup_Probe, ok: bool) {
	testing.expect(t, p.out == -1 && p.errs == -1 && p.own.reaped && card(release_plan(p.own)) == 0)
	before := [5]int{r.count, r.waits, r.reaps, r.signals, r.looks}
	testing.expect_value(t, close_helper(p), ok)
	testing.expect_value(t, [5]int{r.count, r.waits, r.reaps, r.signals, r.looks}, before)
	testing.expect_value(t, r.reaps, 1)
}

// Create a private layout, including canonical paths for the inbox path walk.
@(private = "file")
cleanup_layout :: proc(t: ^testing.T) -> (string, bool) {
	dir, err := os.make_directory_temp("", "voice-cleanup-*", context.temp_allocator)
	if !testing.expect(t, err == nil) {return "", false}
	absolute: Path
	cdir, clone_err := strings.clone_to_cstring(dir, context.temp_allocator)
	if clone_err == nil && path_resolve(cdir, &absolute) {
		canonical, canonical_err := strings.clone(path_string(&absolute), context.temp_allocator)
		if testing.expect(t, canonical_err == nil) {return canonical, true}
	} else {
		testing.expect(t, false, "cannot resolve private voice fixture")
	}
	testing.expect(t, os.remove_all(dir) == nil)
	return "", false
}

@(private = "file")
cleanup_fixture :: proc(t: ^testing.T, h: ^Helper, name, contents: string, seed_identity: bool) -> bool {
	if !testing.expect(t, path_set(&h.path, name)) {return false}
	if !testing.expect(t, os.write_entire_file(name, transmute([]u8)contents) == nil) {return false}
	if !testing.expect(t, posix.chmod(path_c(&h.path), {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return false}
	if seed_identity {
		st: posix.stat_t
		if !testing.expect(t, posix.lstat(path_c(&h.path), &st) == .OK) {return false}
		h.id = identity_of(&st)
	}
	return true
}

@(private = "file")
verification_cleanup_rows :: proc(t: ^testing.T) {
	// SHA-256 was computed independently over these literal script bytes.
	FIXTURE :: `#!/bin/sh
printf "%s\n" "$@" > "$0.argv"
printf "[]"
`
	DIGEST :: "504191d5c24fefa7db3659ab5d7628d1726ec321a71d2ce4feedf082961b6f63\n"
	Case :: struct {
		faults: bit_set[Close_Site],
		bad_token, missing_binary: bool,
		reason: string,
	}
	for row in ([]Case{
		{{}, false, false, ""},
		{{.Binary}, false, false, CLOSE_FAILURE},
		{{.Digest}, false, false, CLOSE_FAILURE},
		{{.Binary, .Digest}, false, false, CLOSE_FAILURE},
		{{.Binary, .Digest}, true, false, "voice helper digest mismatch"},
		{{.Digest}, false, true, "voice helper digest is unavailable"},
	}) {
		dir, ok := cleanup_layout(t)
		if !ok {return}
		defer testing.expect(t, os.remove_all(dir) == nil)
		name := under(dir, "helper")
		marker := under(dir, "helper.argv")
		h: Helper
		if row.missing_binary {
			if !testing.expect(t, path_set(&h.path, name)) {return}
		} else if !cleanup_fixture(t, &h, name, FIXTURE, false) {return}
		token := row.bad_token ? "wrong\n" : DIGEST
		if !testing.expect(t, os.write_entire_file(under(dir, "helper.sha256"), transmute([]u8)token) == nil) {return}

		r := Cleanup_Probe{faults = row.faults, unverified = &h}
		reason := verify_helper(&h, cleanup_ops(&r))
		testing.expect_value(t, reason, row.reason)
		testing.expect(t, !r.published_at_close)
		testing.expect_value(t, r.events[0].site, row.missing_binary ? Close_Site.Digest : Close_Site.Binary)
		if !row.missing_binary {
			testing.expect_value(t, r.events[1].site, Close_Site.Digest)
			testing.expect(t, r.events[0].fd != r.events[1].fd)
		}
		sites: bit_set[Close_Site] = {.Digest}
		if !row.missing_binary {sites += {.Binary}}
		expect_cleanup_closes(t, &r, sites)

		// Mirror run_platform's discover/verify guard with this private path.
		// Only a successful verification grants the caller authority to launch.
		launched := Cleanup_Probe{}
		if reason == "" {
			st: posix.stat_t
			testing.expect(t, posix.lstat(path_c(&h.path), &st) == .OK)
			testing.expect(t, h.id != (Identity{}) && h.id == identity_of(&st))
			testing.expect_value(t, run_helper(&h, Request{op = .Devices}, cleanup_ops(&launched)), 0)
		}
		if row.reason == "" {
			argv, err := os.read_entire_file(marker, context.temp_allocator)
			testing.expect(t, err == nil && string(argv) == "devices\n")
			expect_cleanup_closes(t, &launched, {.Out_Write, .Err_Write, .Out_Read, .Err_Read})
			testing.expect_value(t, launched.reaps, 1)
			testing.expect_value(t, launched.attempts, 1)
		} else {
			testing.expect(t, h.id == (Identity{}) && !present(marker))
			testing.expect(t, launched.count == 0 && launched.waits == 0 && launched.signals == 0 && launched.attempts == 0)
		}
	}
}

// Use an intentionally closed private number with no intervening FD
// acquisition. This makes EBADF deterministic without touching standard FDs.
@(private = "file")
failed_real_close_is_consumed :: proc(t: ^testing.T) {
	pair: [2]i32
	if !private_cleanup_pipe(t, &pair) {return}
	defer close_fixture_fd(t, &pair[1])
	fd := pair[0]
	if !close_fixture_fd(t, &pair[0]) {return}
	r := Cleanup_Probe{}
	slot := fd
	testing.expect(t, !close_fd(&slot, .Out_Read, cleanup_ops(&r)))
	testing.expect_value(t, slot, i32(-1))
	testing.expect_value(t, r.events[0].fd, fd)
	expect_cleanup_closes(t, &r, {.Out_Read})
}

@(private = "file")
launch_cleanup_rows :: proc(t: ^testing.T) {
	dir, ok := cleanup_layout(t)
	if !ok {return}
	defer testing.expect(t, os.remove_all(dir) == nil)
	h: Helper
	if !cleanup_fixture(t, &h, under(dir, "helper"), "#!/bin/sh\nexit 0\n", true) {return}
	invalid: Helper
	if !cleanup_fixture(t, &invalid, under(dir, "invalid"), "not an executable\n", true) {return}
	inbox := under(dir, "inbox")
	source := posix.open("/dev/null", {.CLOEXEC}, {})
	if !testing.expect(t, source > 2) {
		if source >= 0 {
			testing.expect_value(t, posix.close(source), posix.result.OK)
		}
		return
	}
	defer testing.expect_value(t, posix.close(source), posix.result.OK)
	faults := [?]bit_set[Close_Site]{
		{.Out_Write}, {.Err_Write}, {.Out_Write, .Err_Write},
		{.Out_Write, .Out_Read}, {.Err_Write, .Err_Read},
		{.Out_Write, .Err_Write, .Out_Read, .Err_Read},
	}
	for req in ([]Request{
		{op = .Devices},
		{op = .Listen, config = default_config(), inbox = inbox, voice_processing = true},
	}) {
		argv: Argv
		if !testing.expect(t, helper_argv(&argv, path_c(&h.path), req)) {return}
		for sites in faults {
			r := Cleanup_Probe{faults = sites}
			p: Process
			reason := spawn_helper(&h, &argv, &p, cleanup_ops(&r))
			defer close_helper(&p)
			testing.expect_value(t, reason, SHUTDOWN_FAILURE)
			expect_cleanup_closes(t, &r, {.Out_Write, .Err_Write, .Out_Read, .Err_Read})
			testing.expect_value(t, r.events[0].site, Close_Site.Out_Write)
			testing.expect_value(t, r.events[1].site, Close_Site.Err_Write)
			testing.expect_value(t, r.attempts, 0)
			testing.expect(t, p.close_failed && !p.lost && p.own.spawned)
			if !testing.expect(t, p.own.reaped && p.out == -1 && p.errs == -1) {return}

			// Occupy exactly the just-released private number without replacing
			// an open descriptor. A stale retry would close this caller-owned fd.
			released: i32 = -1
			for e in r.events[:min(r.count, len(r.events))] {
				if e.site == .Out_Read {released = e.fd}
			}
			if !testing.expect(t, released > 2 && closed(released)) {return}
			reused := posix.fcntl(source, .DUPFD_CLOEXEC, released)
			defer if reused >= 0 {testing.expect_value(t, c_close(reused), i32(0))}
			if !testing.expect_value(t, reused, released) {return}
			expect_released(t, &p, &r, false)
			testing.expect(t, !closed(reused), "cleanup closed the caller's reused fd")

			command := Cleanup_Probe{faults = sites}
			testing.expect_value(t, run_helper(&h, req, cleanup_ops(&command)), 1)
			expect_cleanup_closes(t, &command, {.Out_Write, .Err_Write, .Out_Read, .Err_Read})
			testing.expect(t, command.reaps == 1 && command.attempts == 0 && !present(inbox))
		}

		bad_argv: Argv
		if !testing.expect(t, helper_argv(&bad_argv, path_c(&invalid.path), req)) {return}
		rollback := Cleanup_Probe{faults = {.Out_Write, .Err_Write, .Out_Read, .Err_Read}}
		p: Process
		reason := spawn_helper(&invalid, &bad_argv, &p, cleanup_ops(&rollback))
		defer close_helper(&p)
		testing.expect_value(t, reason, "cannot start the voice helper")
		expect_cleanup_closes(t, &rollback, rollback.faults)
		testing.expect(t, p.out == -1 && p.errs == -1 && p.own == (Ownership{}))
		testing.expect(t, rollback.looks == 0 && rollback.waits == 0 && rollback.signals == 0 && rollback.attempts == 0)
	}
}

// Limited tracks all live blocks and their sizes. The close probe identifies
// the sole survivor of run_devices; the allocator counts release of that
// exact pointer, including on every veto and on a refused emit.
@(private = "file")
Render_Tracking :: struct {
	limited: Limited,
	wanted_size: int,
	result: rawptr,
	frees: int,
}

@(private = "file")
render_tracking_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	a := (^Render_Tracking)(data)
	if mode == .Free && old_memory != nil && old_memory == a.result {
		a.frees += 1
		// Keep a double-free regression reportable without freeing twice.
		if a.frees > 1 {return nil, nil}
	}
	return limited_proc(&a.limited, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
cleanup_now :: proc(data: rawptr) -> u64 {
	r := (^Cleanup_Probe)(data)
	if r.late {
		r.late_clocks += 1
		r.closes_at_clock = r.count
	}
	if r.give_up != 0 && now_ms() > r.give_up {return max(u64)}
	return r.now
}

@(private = "file")
cleanup_stop :: proc(data: rawptr) -> bool {
	r := (^Cleanup_Probe)(data)
	if r.late {
		r.late_stops += 1
		r.closes_at_stop = r.count
	}
	return r.stop
}

@(private = "file")
Inventory_Cleanup_Case :: struct {
	ms: u64,
	stop, refuse: bool,
	faults: bit_set[Close_Site],
	reason: string,
	status, calls: int,
}

@(private = "file")
check_inventory_finish :: proc(t: ^testing.T, p: ^Process, r: ^Cleanup_Probe, row: Inventory_Cleanup_Case, want: string, sites: bit_set[Close_Site]) {
	track := Render_Tracking{limited = {backing = context.allocator, left = 128}, wanted_size = len(want)}
	r.render = &track // lifetime: only while finish_devices is on the stack
	r.process = p
	defer {
		r.render = nil
		r.process = nil
	}
	r.now, r.final_ms, r.final_stop = 9999, row.ms, row.stop
	r.refuse = row.refuse
	r.give_up = now_ms() + 30_000
	deadline := Deadline{now = cleanup_now, stop = cleanup_stop, data = r, at = 10_000, limited = true}
	reason: string
	{
		context.allocator = mem.Allocator{render_tracking_proc, &track}
		reason = finish_devices(p, deadline)
	}
	testing.expectf(t, reason == row.reason, "inventory ms=%d stop=%v faults=%v refuse=%v: got %q, want %q",
		row.ms, row.stop, row.faults, row.refuse, reason, row.reason)
	testing.expect_value(t, helper_status(p, .Devices, reason), row.status)
	expect_cleanup_closes(t, r, sites)
	testing.expect_value(t, p.close_failed, card(row.faults) != 0)
	expect_released(t, p, r, card(row.faults) == 0)
	testing.expect_value(t, r.reaps_at_out_close, 1)
	testing.expect_value(t, track.limited.live, 0)
	testing.expect_value(t, track.limited.mismatched, 0)
	testing.expect_value(t, track.result != nil, len(want) > 0)
	testing.expect_value(t, track.frees, len(want) > 0 ? 1 : 0)
	eligible := card(row.faults) == 0 && len(want) > 0
	testing.expect_value(t, r.late_stops, eligible ? 1 : 0)
	testing.expect_value(t, r.late_clocks, eligible && !row.stop ? 1 : 0)
	if eligible {
		testing.expect_value(t, r.closes_at_stop, r.count)
		if !row.stop {testing.expect_value(t, r.closes_at_clock, r.count)}
	}
	testing.expect_value(t, r.attempts, row.calls)
	testing.expect_value(t, r.lines.count, row.calls)
	if row.calls > 0 {
		testing.expect(t, r.released_at_emit)
		testing.expect_value(t, r.samples_at_emit, [2]int{1, 1})
		testing.expect_value(t, string(r.lines.text[0][:r.lines.len[0]]), want)
	}
}

@(private = "file")
await_fixture_output :: proc(t: ^testing.T, fd: i32) -> bool {
	poll := Pollfd{fd = fd, events = POLLIN}
	at := now_ms() + 10_000
	for now_ms() < at {
		n := c_poll(&poll, 1, 100)
		if n > 0 {return true}
		if n < 0 && posix.errno() != .EINTR {break}
	}
	return testing.expect(t, false, "offline script did not make stdout ready")
}

@(private = "file")
inventory_cleanup_rows :: proc(t: ^testing.T) {
	TIMEOUT :: "voice device list timed out"
	ALL_PIPES :: bit_set[Close_Site]{.Out_Write, .Err_Write, .Out_Read, .Err_Read}
	dir, ok := cleanup_layout(t)
	if !ok {return}
	defer testing.expect(t, os.remove_all(dir) == nil)

	Source :: struct {input, output: string}
	for source, i in ([]Source{
		{"[]", "\n"},
		{`[{"uid":"b","name":"Second","default":false},{"name":"First","default":true,"uid":"a"}]`,
		 `{"isDefault":false,"name":"Second","uid":"b"}` + "\n" + `{"isDefault":true,"name":"First","uid":"a"}` + "\n"},
		{"[", ""},
	}) {
		h: Helper
		body := fmt.tprintf("#!/bin/sh\nexec 2>&-\nprintf '%%s' '%s'\n", source.input)
		if !cleanup_fixture(t, &h, fmt.tprintf("%s/inventory-%d", dir, i), body, true) {return}
		argv: Argv
		req := Request{op = .Devices}
		if !testing.expect(t, helper_argv(&argv, path_c(&h.path), req)) {return}

		cases := [?]Inventory_Cleanup_Case{
			{9999, false, false, {}, "", 0, 1},
			{10000, false, false, {}, TIMEOUT, 1, 0},
			{10001, false, false, {}, TIMEOUT, 1, 0},
			{9999, true, false, {}, "cancelled", 1, 0},
			{10000, true, false, {}, "cancelled", 1, 0},
			{9999, false, true, {}, "writing the result failed", 1, 1},
		}
		for row in cases {
			if source.output == "" {break}
			inventory_script_finish(t, &h, &argv, row, source.output, ALL_PIPES)
		}
		faults := [?]bit_set[Close_Site]{{.Out_Read}, {.Err_Read}, {.Out_Read, .Err_Read}}
		for fault in faults {
			if source.output == "" {
				row := Inventory_Cleanup_Case{10000, true, false, fault, "invalid voice device list", 1, 0}
				inventory_script_finish(t, &h, &argv, row, "", ALL_PIPES)
				continue
			}
			for ms in ([?]u64{9999, 10000}) {
				for stop in ([?]bool{false, true}) {
					row := Inventory_Cleanup_Case{ms, stop, false, fault, SHUTDOWN_FAILURE, 1, 0}
					inventory_script_finish(t, &h, &argv, row, source.output, ALL_PIPES)
				}
			}
		}
		if source.output == "" {continue}
		for fault in ([?]bit_set[Close_Site]{{}, {.Out_Read}, {.Err_Read}, {.Out_Read, .Err_Read}}) {
			r := Cleanup_Probe{faults = fault}
			clean := card(fault) == 0
			testing.expect_value(t, run_helper(&h, req, cleanup_ops(&r)), clean ? 0 : 1)
			expect_cleanup_closes(t, &r, ALL_PIPES)
			testing.expect_value(t, r.reaps, 1)
			testing.expect_value(t, r.attempts, clean ? 1 : 0)
			if clean {testing.expect_value(t, string(r.lines.text[0][:r.lines.len[0]]), source.output)}
		}
	}
	inventory_held_stderr(t)
}

@(private = "file")
inventory_script_finish :: proc(t: ^testing.T, helper: ^Helper, argv: ^Argv, row: Inventory_Cleanup_Case, want: string, sites: bit_set[Close_Site]) {
	r := Cleanup_Probe{faults = row.faults}
	p: Process
	reason := spawn_helper(helper, argv, &p, cleanup_ops(&r))
	defer close_helper(&p)
	if !testing.expect_value(t, reason, "") || !await_fixture_output(t, p.out) {return}
	// The script closes stderr before making stdout ready. Consume that EOF
	// before the read loop so an error has to survive the cleared ownership.
	if !testing.expect(t, pump_stderr(&p, 0)) {return}
	testing.expect(t, !p.own.stderr_open && p.errs == -1)
	testing.expect_value(t, p.close_failed, .Err_Read in row.faults)
	testing.expect_value(t, r.count, 3)
	testing.expect_value(t, r.events[2].site, Close_Site.Err_Read)
	check_inventory_finish(t, &p, &r, row, want, sites)
}

@(private = "file")
private_cleanup_pipe :: proc(t: ^testing.T, fds: ^[2]i32) -> bool {
	if !testing.expect(t, c_pipe(fds) == 0) {return false}
	if testing.expect(t, fds[0] > 2 && fds[1] > 2) {return true}
	for fd in fds^ {testing.expect_value(t, c_close(fd), i32(0))}
	return false
}

@(private = "file")
close_fixture_fd :: proc(t: ^testing.T, slot: ^i32) -> bool {
	if slot^ < 0 {return true}
	fd := slot^
	slot^ = -1
	return testing.expect_value(t, c_close(fd), i32(0))
}

@(private = "file")
inventory_held_stderr :: proc(t: ^testing.T) {
	for fault in ([?]bit_set[Close_Site]{{}, {.Err_Read}, {.Out_Read, .Err_Read}}) {
		out, errs: [2]i32
		if !private_cleanup_pipe(t, &out) {return}
		defer close_fixture_fd(t, &out[0])
		defer close_fixture_fd(t, &out[1])
		if !private_cleanup_pipe(t, &errs) {return}
		defer close_fixture_fd(t, &errs[0])
		defer close_fixture_fd(t, &errs[1])
		inventory: string : "[]"
		if !testing.expect(t, write_all(out[1], transmute([]u8)inventory)) || !close_fixture_fd(t, &out[1]) {
			return
		}

		r := Cleanup_Probe{faults = fault, fake = true}
		p := Process{pid = FAKE_PID, out = out[0], errs = -1,
			own = {spawned = true, stdout_open = true}, ops = cleanup_ops(&r)}
		out[0] = -1
		defer close_helper(&p)
		// Script an already collected leader, with a separately owned
		// diagnostic pipe. Attaching the reader after the scripted collection
		// lets final drain see a genuinely open writer without waiting out TERM.
		if !testing.expect(t, end_helper(&p) && r.reaps == 1 && r.signals == 2) {return}
		p.errs, p.own.stderr_open, errs[0] = errs[0], true, -1
		testing.expect(t, !pump_stderr(&p, 0))
		clean := card(fault) == 0
		row := Inventory_Cleanup_Case{9999, false, false, fault, clean ? "" : SHUTDOWN_FAILURE, clean ? 0 : 1, clean ? 1 : 0}
		check_inventory_finish(t, &p, &r, row, "\n", {.Out_Read, .Err_Read})
		testing.expect(t, !closed(errs[1]), "cleanup consumed the test's writer")
		testing.expect_value(t, r.events[0].site, Close_Site.Out_Read)
		testing.expect_value(t, r.events[1].site, Close_Site.Err_Read)
	}
}

@(private = "file")
capture_cleanup_read :: proc(data: rawptr, n: ^int, failure: ^posix.Errno) {
	r := (^Cleanup_Probe)(data)
	race_read(&r.race, n, failure)
}

@(private = "file")
Capture_Cleanup_Case :: struct {
	cancel, truncated: bool,
	exit_status: i32,
	faults: bit_set[Close_Site],
	refuse, published: bool,
	operation_reason, final_reason: string,
	status: int,
}

@(private = "file")
capture_wire :: proc(out: []u8, header: string, truncated: bool) -> int {
	used := copy(out, header)
	prefix := [4]u8{0x80, 0x02, 0, 0}
	used += copy(out[used:], prefix[:])
	sample := [2]u8{0xe8, 0x03}
	for _ in 0 ..< 320 {used += copy(out[used:], sample[:])}
	if truncated {
		out[used] = 2
		used += 1
	}
	return used
}

@(private = "file")
capture_cleanup_rows :: proc(t: ^testing.T, header: string) {
	FAILED :: "voice helper failed"
	TRUNCATED :: "truncated voice frame"
	dir, ok := cleanup_layout(t)
	if !ok {return}
	defer testing.expect(t, os.remove_all(dir) == nil)
	defer intrinsics.atomic_store(&cancel_flag, 0)

	config := Config{threshold_db = -45, min_speech_ms = 10, silence_ms = 10, max_ms = 2000}
	unlimited_capture_read(t)
	for row, i in ([]Capture_Cleanup_Case{
		{false, false, 0, {}, false, true, "", "", 0},
		{false, false, 0, {.Out_Read}, false, true, "", SHUTDOWN_FAILURE, 1},
		{false, false, 0, {.Err_Read}, false, true, "", SHUTDOWN_FAILURE, 1},
		{false, false, 0, {.Out_Read, .Err_Read}, false, true, "", SHUTDOWN_FAILURE, 1},
		{true,  false, 0, {}, false, true, "", "", 0},
		{true,  false, 0, {.Out_Read}, false, true, "", SHUTDOWN_FAILURE, 1},
		{true,  false, 0, {.Err_Read}, false, true, "", SHUTDOWN_FAILURE, 1},
		{true,  false, 0, {.Out_Read, .Err_Read}, false, true, "", SHUTDOWN_FAILURE, 1},
		{false, false, 0, {.Out_Read, .Err_Read}, true, true, ANNOUNCEMENT_FAILURE, ANNOUNCEMENT_FAILURE, 1},
		{false, true,  0, {.Out_Read, .Err_Read}, false, false, TRUNCATED, TRUNCATED, 1},
		{false, false, 4, {.Out_Read, .Err_Read}, false, false, FAILED, FAILED, 1},
	}) {
		wire: [1024]u8
		used := capture_wire(wire[:], header, row.truncated)
		inbox := fmt.tprintf("%s/direct-%d", dir, i)
		capture_pipe_finish(t, wire[:used], inbox, config, row)
		if !row.cancel {
			capture_script_finish(t, wire[:used], fmt.tprintf("%s/command-%d", dir, i), config, row)
		}
	}
}

// Exercise the same read boundary used by run_capture with an injected clock
// beyond the inventory limit. An unlimited deadline doesn't consult it.
@(private = "file")
unlimited_capture_read :: proc(t: ^testing.T) {
	pair: [2]i32
	if !private_cleanup_pipe(t, &pair) {return}
	defer close_fixture_fd(t, &pair[0])
	defer close_fixture_fd(t, &pair[1])
	byte := [1]u8{42}
	if !testing.expect(t, write_all(pair[1], byte[:])) {return}
	r := Cleanup_Probe{now = 10_001, late = true}
	p := Process{out = pair[0], errs = -1, own = {stdout_open = true}}
	got: [1]u8
	n, result := read_stdout(&p, got[:], Deadline{now = cleanup_now, data = &r}, .Observed_First)
	testing.expect(t, n == 1 && result == .Data && got == byte)
	testing.expect_value(t, r.late_clocks, 0)
}

@(private = "file")
capture_pipe_finish :: proc(t: ^testing.T, wire: []u8, inbox: string, config: Config, row: Capture_Cleanup_Case) {
	intrinsics.atomic_store(&cancel_flag, 0)
	defer intrinsics.atomic_store(&cancel_flag, 0)
	out, errs: [2]i32
	if !private_cleanup_pipe(t, &out) {return}
	defer close_fixture_fd(t, &out[0])
	defer close_fixture_fd(t, &out[1])
	if !private_cleanup_pipe(t, &errs) {return}
	defer close_fixture_fd(t, &errs[0])
	defer close_fixture_fd(t, &errs[1])
	if !testing.expect(t, write_all(out[1], wire)) || !close_fixture_fd(t, &errs[1]) {return}
	if !row.cancel && !close_fixture_fd(t, &out[1]) {return}

	r := Cleanup_Probe{faults = row.faults, fake = true, status = row.exit_status << 8, refuse = row.refuse,
		race = {at = row.cancel ? Raise.At_Live_Data : Raise.Never, writer = out[1]}}
	p := Process{pid = FAKE_PID, out = out[0], errs = errs[0],
		own = {spawned = true, stdout_open = true, stderr_open = true}, ops = cleanup_ops(&r)}
	out[0], errs[0] = -1, -1
	p.ops.read = capture_cleanup_read
	defer close_helper(&p)
	if !testing.expect(t, pump_stderr(&p, 0)) {return}
	testing.expect(t, !p.own.stderr_open && p.errs == -1)
	testing.expect_value(t, p.close_failed, .Err_Read in row.faults)
	testing.expect_value(t, r.count, 1)
	testing.expect_value(t, r.events[0].site, Close_Site.Err_Read)

	old, saved, seeded := seed_capture_inbox(t, inbox)
	if !seeded {return}
	stream: Stream
	if !testing.expect(t, stream_init(&stream)) {return}
	defer stream_destroy(&stream)
	d: Detector
	if !testing.expect(t, detector_init(&d, config)) {return}
	defer detector_destroy(&d)
	pub := Publisher{box = {path = inbox, retention = retention_of(0)}, emit = cleanup_emit, data = &r}
	reason := run_capture(&p, &stream, &d, &pub)
	testing.expectf(t, reason == row.operation_reason, "capture exit=%d cancel=%v truncate=%v faults=%v refuse=%v: got %q, want %q",
		row.exit_status, row.cancel, row.truncated, row.faults, row.refuse, reason, row.operation_reason)
	testing.expect_value(t, r.race.fired, row.cancel)
	testing.expect_value(t, pub.sequence, row.published ? u64(1) : u64(0))
	intrinsics.atomic_store(&cancel_flag, 0)
	clean := close_helper(&p)
		testing.expect_value(t, clean, card(row.faults) == 0)
	testing.expect_value(t, p.close_failed, card(row.faults) != 0)
	if !clean && reason == "" {reason = SHUTDOWN_FAILURE}
	testing.expect_value(t, reason, row.final_reason)
	testing.expect_value(t, helper_status(&p, .Listen, reason), row.status)
	expect_cleanup_closes(t, &r, {.Out_Read, .Err_Read})
	expect_released(t, &p, &r, clean)
	check_capture_files(t, &r, inbox, old, saved, row.published)
}

@(private = "file")
capture_script_finish :: proc(t: ^testing.T, wire: []u8, base: string, config: Config, row: Capture_Cleanup_Case) {
	h: Helper
	body := fmt.tprintf("#!/bin/sh\nexec 2>&-\n/bin/cat \"$0.wire\"\nexit %d\n", row.exit_status)
	if !cleanup_fixture(t, &h, base, body, true) {return}
	if !testing.expect(t, os.write_entire_file(fmt.tprintf("%s.wire", base), wire) == nil) {return}
	inbox := fmt.tprintf("%s-inbox", base)
	old, saved, seeded := seed_capture_inbox(t, inbox)
	if !seeded {return}
	r := Cleanup_Probe{faults = row.faults, refuse = row.refuse}
	req := Request{op = .Listen, inbox = inbox, config = config, voice_processing = true}
	testing.expect_value(t, run_helper(&h, req, cleanup_ops(&r)), row.status)
	expect_cleanup_closes(t, &r, {.Out_Write, .Err_Write, .Out_Read, .Err_Read})
	testing.expect_value(t, r.reaps, 1)
	check_capture_files(t, &r, inbox, old, saved, row.published)
}

@(private = "file")
seed_capture_inbox :: proc(t: ^testing.T, inbox: string) -> (string, []u8, bool) {
	OLD :: "voice-0-0.wav"
	box := Inbox{path = inbox, retention = retention_of(0)}
	final: Path
	if !testing.expect_value(t, inbox_commit(&box, OLD, {7}, &final), Inbox_Error.None) {return "", nil, false}
	old := under(inbox, OLD)
	saved, err := os.read_entire_file(old, context.temp_allocator)
	if !testing.expect(t, err == nil) {return "", nil, false}
	// An existing final name is a collision even though the staged bytes
	// differ. Keep the original as a canary through the capture and cleanup.
	if !testing.expect_value(t, inbox_commit(&box, OLD, {8}, &final), Inbox_Error.Collision) {return "", nil, false}
	return old, saved, true
}

@(private = "file")
check_capture_files :: proc(t: ^testing.T, r: ^Cleanup_Probe, inbox, old: string, saved: []u8, published: bool) {
	expect_calls := published ? 1 : 0
	testing.expect_value(t, r.attempts, expect_calls)
	testing.expect_value(t, r.lines.count, expect_calls)
	after, after_err := os.read_entire_file(old, context.temp_allocator)
	testing.expect(t, after_err == nil && string(after) == string(saved), "the older segment changed")
	names, listed := segments(inbox)
	testing.expect(t, listed)
	testing.expect_value(t, len(names), 1 + expect_calls)
	if !published || len(names) != 2 {return}

	for name in names {
		path := under(inbox, name)
		if path == old {continue}
		testing.expect(t, strings.has_suffix(name, "-1.wav"))
		data, err := os.read_entire_file(path, context.temp_allocator)
		if !testing.expect(t, err == nil && len(data) == 684) {return}
		wav := [44]u8{
			'R', 'I', 'F', 'F', 0xa4, 0x02, 0, 0,
			'W', 'A', 'V', 'E', 'f', 'm', 't', ' ', 16, 0, 0, 0,
			1, 0, 1, 0, 0x80, 0x3e, 0, 0, 0x00, 0x7d, 0, 0, 2, 0, 16, 0,
			'd', 'a', 't', 'a', 0x80, 0x02, 0, 0,
		}
		testing.expect_value(t, string(data[:44]), string(wav[:]))
		first_difference := -1
		for sample in 0 ..< 320 {
			offset := 44 + 2 * sample
			if data[offset] != 0xe8 || data[offset + 1] != 0x03 {
				first_difference = sample
				break
			}
		}
		testing.expectf(t, first_difference == -1, "first differing WAV sample at %d", first_difference)
		allocator := context.allocator
		want, ok := render_line_checked(320, path, peak_db({1000}), allocator)
		if testing.expect(t, ok) {
			defer delete(want, allocator)
			testing.expect_value(t, string(r.lines.text[0][:r.lines.len[0]]), want)
		}
	}
}
