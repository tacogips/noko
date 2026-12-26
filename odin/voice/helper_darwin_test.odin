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
	root: Script
	if !script_helper(t, "exit 0\n", &root) {return}
	HEADER :: `{"protocol":1,"sampleRate":16000,"channels":1,"format":"s16le"}` + "\n"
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
