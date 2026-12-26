package sandbox

// The start of sandbox-exec, the relay of its output and the stop of its
// process group. One loop, no threads.

import libc "core:c"
import "core:sys/posix"
import "core:time"

foreign import sandbox_libc "system:System"

// The same signatures as the other spawning hosts of the program.
@(default_calling_convention = "c")
foreign sandbox_libc {
	@(private = "file", link_name = "posix_spawn")
	sb_spawn :: proc(pid: ^libc.int, path: cstring, actions: ^rawptr, attr: ^rawptr, argv: [^]cstring, envp: [^]cstring) -> libc.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_init")
	sb_actions_init :: proc(actions: ^rawptr) -> libc.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_destroy")
	sb_actions_destroy :: proc(actions: ^rawptr) -> libc.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_adddup2")
	sb_actions_dup2 :: proc(actions: ^rawptr, from, to: libc.int) -> libc.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_addopen")
	sb_actions_open :: proc(actions: ^rawptr, fd: libc.int, path: cstring, flags: libc.int, mode: u16) -> libc.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_addfchdir_np")
	sb_actions_fchdir :: proc(actions: ^rawptr, fd: libc.int) -> libc.int ---
	@(private = "file", link_name = "posix_spawnattr_init")
	sb_attr_init :: proc(attr: ^rawptr) -> libc.int ---
	@(private = "file", link_name = "posix_spawnattr_destroy")
	sb_attr_destroy :: proc(attr: ^rawptr) -> libc.int ---
	@(private = "file", link_name = "posix_spawnattr_setflags")
	sb_attr_flags :: proc(attr: ^rawptr, flags: libc.short) -> libc.int ---
	@(private = "file", link_name = "posix_spawnattr_setpgroup")
	sb_attr_pgroup :: proc(attr: ^rawptr, pgroup: libc.int) -> libc.int ---
	@(private = "file", link_name = "posix_spawnattr_setsigmask")
	sb_attr_mask :: proc(attr: ^rawptr, set: ^u32) -> libc.int ---
	@(private = "file", link_name = "posix_spawnattr_setsigdefault")
	sb_attr_default :: proc(attr: ^rawptr, set: ^u32) -> libc.int ---
}

@(private = "file")
SPAWN_SETPGROUP :: 0x0002
@(private = "file")
SPAWN_SETSIGDEF :: 0x0004
@(private = "file")
SPAWN_SETSIGMASK :: 0x0008
@(private = "file")
SPAWN_CLOEXEC_DEFAULT :: 0x4000

@(private = "file")
TERM_GRACE :: 200 * time.Millisecond
@(private = "file")
KILL_LIMIT :: 2 * time.Second
@(private = "file")
DRAIN_LIMIT :: 500 * time.Millisecond
// After a normal end an open reader this long without data is a process that
// left the group.
@(private = "file")
SILENCE_LIMIT :: 500 * time.Millisecond
@(private = "file")
MAX_WAIT_MS :: 50
@(private = "file")
STOP_WAIT_MS :: 2
// PIPE_BUF: a write of this size after a successful poll does not block.
@(private = "file")
CHUNK :: 512

// Only ESRCH proves that no member is left. macOS answers EPERM while members
// are exiting and for the unreaped leader.
@(private)
group_state :: proc "contextless" (ok: bool, err: posix.Errno) -> Group {
	if ok {return .Live}
	#partial switch err {
	case .EPERM: return .Ending
	case .ESRCH: return .Gone
	}
	return .Live
}

// One stream of the command and the caller's descriptor it goes to.
@(private)
Relay :: struct {
	reader:  posix.FD, // ours, valid only while open
	sink:    posix.FD, // the caller's
	buf:     []u8, // lifetime: the arena of the Plan
	off:     int,
	len:     int, // bytes of buf that are filled
	heard:   time.Tick,
	open:    bool,
	dead:    bool, // the sink failed: read and drop
	regular: bool, // a file: written without a poll
	lost:    bool, // output of the command did not reach the caller
}

@(private = "file")
lift :: proc "contextless" (fd: posix.FD) -> (posix.FD, bool) {
	if fd >= 3 {return fd, true}
	lifted := posix.FD(posix.fcntl(fd, .DUPFD_CLOEXEC, libc.int(3)))
	return lifted, lifted >= 0
}

// Both ends close on exec and are 3 or above, even when a standard descriptor
// of the caller is closed. On failure nothing is left open.
@(private = "file")
make_pipe :: proc "contextless" () -> (reader, writer: posix.FD, ok: bool) {
	ends: [2]posix.FD
	if posix.pipe(&ends) != .OK {return -1, -1, false}
	for &end in ends {
		high, lifted := lift(end)
		if !lifted {
			posix.close(ends[0])
			posix.close(ends[1])
			return -1, -1, false
		}
		if high != end {posix.close(end)}
		end = high
	}
	if posix.fcntl(ends[0], .SETFD, libc.int(posix.FD_CLOEXEC)) == -1 ||
	   posix.fcntl(ends[1], .SETFD, libc.int(posix.FD_CLOEXEC)) == -1 ||
	   posix.fcntl(ends[0], .SETFL, transmute(libc.int)posix.O_Flags{.NONBLOCK}) == -1 {
		posix.close(ends[0])
		posix.close(ends[1])
		return -1, -1, false
	}
	return ends[0], ends[1], true
}

// Starts sandbox-exec as the leader of its own group. input < 0 is /dev/null.
@(private = "file")
spawn :: proc(plan: ^Plan, input, out, errors: posix.FD) -> (pid: libc.int, ok: bool) {
	actions, attr: rawptr
	if sb_actions_init(&actions) != 0 {return 0, false}
	defer sb_actions_destroy(&actions)
	if sb_attr_init(&attr) != 0 {return 0, false}
	defer sb_attr_destroy(&attr)

	if input < 0 {
		if sb_actions_open(&actions, 0, "/dev/null", 0, 0) != 0 {return 0, false}
	} else if sb_actions_dup2(&actions, libc.int(input), 0) != 0 {
		return 0, false
	}
	if sb_actions_dup2(&actions, libc.int(out), 1) != 0 || sb_actions_dup2(&actions, libc.int(errors), 2) != 0 ||
	   sb_actions_fchdir(&actions, libc.int(plan.work_fd)) != 0 {
		return 0, false
	}
	empty: u32 = 0
	reset := ~(u32(1) << 8 | u32(1) << 16) // every signal but KILL and STOP
	flags := SPAWN_SETPGROUP | SPAWN_SETSIGDEF | SPAWN_SETSIGMASK | SPAWN_CLOEXEC_DEFAULT
	if sb_attr_pgroup(&attr, 0) != 0 || sb_attr_mask(&attr, &empty) != 0 || sb_attr_default(&attr, &reset) != 0 ||
	   sb_attr_flags(&attr, libc.short(flags)) != 0 {
		return 0, false
	}
	child: libc.int
	if sb_spawn(&child, plan.argv[0], &actions, &attr, raw_data(plan.argv), raw_data(plan.envp)) != 0 {
		return 0, false
	}
	return child, true
}

// The first pinned path that no longer is what was admitted.
@(private = "file")
changed_since :: proc(plan: ^Plan) -> (given: string, changed: bool) {
	for g in plan.pinned {
		st: posix.stat_t
		if posix.lstat(g.cpath, &st) != .OK || st.st_dev != g.dev || st.st_ino != g.ino ||
		   full_mode(&st) & TYPE_BITS != g.mode & TYPE_BITS {
			return g.given, true
		}
	}
	return "", false
}

@(private = "file")
close_reader :: proc "contextless" (r: ^Relay) {
	if r.open {posix.close(r.reader)}
	r.open = false
}

// EPIPE is the caller closing its reader, which is not reported. Any other
// failure of the sink loses output.
@(private = "file")
sink_failed :: proc "contextless" (r: ^Relay, err: posix.Errno) {
	if err != .EPIPE {r.lost = true}
	r.dead = true
	r.off, r.len = 0, 0
}

// The effect of one write of buffered bytes. err is read only when n < 0.
@(private)
wrote :: proc "contextless" (r: ^Relay, n: int, err: posix.Errno) {
	if n < 0 {
		if err != .EINTR && err != .EAGAIN {sink_failed(r, err)}
		return
	}
	r.off += n
	if r.off >= r.len {r.off, r.len = 0, 0}
}

// The effect of one read of the command's stream. err is read only when n < 0.
@(private)
received :: proc "contextless" (r: ^Relay, n: int, err: posix.Errno) {
	if n < 0 {
		if err != .EINTR && err != .EAGAIN {
			r.lost = true
			close_reader(r)
		}
		return
	}
	if n == 0 {
		close_reader(r)
		return
	}
	r.heard = time.tick_now()
	if !r.dead {r.off, r.len = 0, n}
}

// Output is lost when the drain ended early or either stream lost bytes,
// whether or not a buffer still holds any.
@(private)
delivery_lost :: proc "contextless" (drained: bool, relays: ^[2]Relay) -> bool {
	return !drained || relays[0].lost || relays[1].lost
}

// One write of what is buffered. limit keeps a blocking pipe or terminal from
// blocking after its poll.
@(private = "file")
flush :: proc "contextless" (r: ^Relay, limit: int) {
	want := min(limit, r.len - r.off)
	n := posix.write(r.sink, raw_data(r.buf[r.off:]), libc.size_t(want))
	// errno is read directly after the failed call.
	err: posix.Errno = .NONE
	if n < 0 {err = posix.errno()}
	wrote(r, int(n), err)
}

@(private = "file")
fill :: proc "contextless" (r: ^Relay) {
	n := posix.read(r.reader, raw_data(r.buf), libc.size_t(len(r.buf)))
	err: posix.Errno = .NONE
	if n < 0 {err = posix.errno()}
	received(r, int(n), err)
}

// Waits at most wait_ms for any stream and moves what is ready.
@(private = "file")
pump :: proc(relays: ^[2]Relay, wait_ms: int) {
	wait := wait_ms
	for &r in relays {
		if r.len > 0 && r.regular {
			flush(&r, r.len - r.off)
			wait = 0
		}
	}
	fds: [4]posix.pollfd
	owner: [4]int
	reading: [4]bool
	n := 0
	for &r, i in relays {
		if r.len > 0 {
			if r.regular {continue}
			fds[n] = {fd = r.sink, events = {.OUT}}
			owner[n], reading[n] = i, false
			n += 1
		} else if r.open {
			fds[n] = {fd = r.reader, events = {.IN}}
			owner[n], reading[n] = i, true
			n += 1
		}
	}
	// With no descriptor this is only the sleep.
	if posix.poll(raw_data(fds[:]), posix.nfds_t(n), libc.int(wait)) <= 0 {return}
	for k in 0 ..< n {
		r := &relays[owner[k]]
		events := fds[k].revents
		if reading[k] {
			// HUP alone is not the end: data may remain.
			if events & {.IN, .HUP, .ERR, .NVAL} != {} {fill(r)}
			continue
		}
		// A pipe without a reader reports HUP without OUT; only the write
		// finds out. Some devices cannot be polled and report NVAL.
		ready := posix.Poll_Event{.OUT, .HUP, .ERR, .NVAL}
		when MUTANT == "sink_hup" {
			ready = {.OUT, .ERR, .NVAL}
		}
		if events & ready != {} {flush(r, CHUNK)}
	}
}

@(private = "file")
signal_group :: proc "contextless" (pid: libc.int, sig: posix.Signal) {
	target := -pid
	when MUTANT == "leader_only" {
		target = pid
	}
	posix.kill(posix.pid_t(target), sig)
}

@(private = "file")
probe_group :: proc "contextless" (pid: libc.int, exited: bool) -> Group {
	when MUTANT == "leader_only" {
		return .Gone if exited else .Live
	}
	ok := posix.kill(posix.pid_t(-pid), .NONE) == .OK
	// Read errno directly after the failed call.
	err: posix.Errno = .NONE
	if !ok {err = posix.errno()}
	return group_state(ok, err)
}

// Blocking: the caller knows that the child has ended.
@(private = "file")
reap :: proc "contextless" (pid: libc.int) -> (status: libc.int, ok: bool) {
	for {
		got := posix.waitpid(posix.pid_t(pid), &status, {})
		if got == posix.pid_t(pid) {return status, true}
		if got >= 0 || posix.errno() != .EINTR {return 0, false}
	}
}

// Watches the started child until it is gone or cannot be confirmed gone.
@(private = "file")
supervise :: proc(plan: ^Plan, pid: libc.int, relays: ^[2]Relay, stop: ^Cancel) -> (result: Result) {
	m: Machine
	started := time.tick_now()
	stopping_since, killing_since, draining_since: time.Tick
	exited, reaped: bool
	status: libc.int
	idle_ms := STOP_WAIT_MS
	for {
		f: Facts
		if !exited {
			info: posix.siginfo_t
			if posix.waitid(.P_PID, posix.id_t(pid), &info, {.EXITED, .NOHANG, .NOWAIT}) == 0 {
				exited = info.si_pid == posix.pid_t(pid)
			} else if posix.errno() != .EINTR {
				// Someone else reaped it: the number may name a stranger now,
				// so nothing is signalled.
				return {outcome = .Not_Stopped}
			}
		}
		f.exited = exited
		if m.phase == .Stopping || m.phase == .Killing || m.phase == .Confirming {
			f.group = probe_group(pid, exited)
		}
		f.cancel = cancelled(stop)
		elapsed := u64(time.duration_nanoseconds(time.tick_since(started))) / u64(time.Millisecond)
		f.deadline = elapsed >= plan.timeout_ms
		f.grace_over = m.phase == .Stopping && time.tick_since(stopping_since) >= TERM_GRACE
		f.kill_over = (m.phase == .Killing || m.phase == .Confirming) && time.tick_since(killing_since) >= KILL_LIMIT
		drained := !relays[0].open && !relays[1].open && relays[0].len == 0 && relays[1].len == 0
		f.drained = drained
		if m.phase == .Draining {
			// A normal end delivers in full to a slow reader within the limit.
			if m.cause == .Exited {
				f.drain_over = f.cancel || f.deadline
			} else {
				f.drain_over = time.tick_since(draining_since) >= DRAIN_LIMIT
			}
		}

		next, act := step(m, f)
		if next.phase != m.phase {
			#partial switch next.phase {
			case .Stopping: stopping_since = time.tick_now()
			case .Killing: killing_since = time.tick_now()
			case .Draining: draining_since = time.tick_now()
			}
		}
		// The silence of a reader counts from the end of the command, not
		// from a quiet stretch while it still ran.
		if m.cause != .Exited && next.cause == .Exited {
			for &r in relays {r.heard = time.tick_now()}
		}
		m = next
		switch act {
		case .Wait:
		case .Term_Group:
			assert(!reaped)
			signal_group(pid, .SIGTERM)
		case .Kill_Group:
			assert(!reaped)
			signal_group(pid, .SIGKILL)
		case .Reap:
			got: bool
			status, got = reap(pid)
			reaped = true
			// Without a status nothing may be called a success.
			if !got {return {outcome = .Not_Stopped}}
		}
		if m.phase == .Lost {
			// The leader may have ended without being reaped.
			if !reaped && exited {reap(pid)}
			return {outcome = .Not_Stopped}
		}
		if m.phase == .Done {
			result.output_lost = delivery_lost(drained, relays)
			break
		}

		wait := MAX_WAIT_MS
		if m.phase == .Killing || m.phase == .Confirming {
			wait = STOP_WAIT_MS
		} else if !relays[0].open && !relays[1].open && relays[0].len == 0 && relays[1].len == 0 {
			wait = idle_ms
			idle_ms = min(idle_ms * 2, MAX_WAIT_MS)
		}
		pump(relays, wait)
		if m.cause == .Exited {
			now := time.tick_now()
			for &r in relays {
				// A full buffer is our own slow sink, not a silent reader.
				if r.len > 0 {r.heard = now}
				if r.open && time.tick_diff(r.heard, now) >= SILENCE_LIMIT {close_reader(&r)}
			}
		}
	}

	switch m.cause {
	case .Exited:
		result.outcome = .Exited
		if posix.WIFSIGNALED(status) {
			result.signal = int(posix.WTERMSIG(status))
			result.code = 128 + result.signal
		} else {
			result.code = int(posix.WEXITSTATUS(status))
		}
	case .Timeout:
		result.outcome = .Timed_Out
	case .Cancelled:
		result.outcome = .Cancelled
	case .None:
		result.outcome = .Not_Stopped // Done is never reached without a cause
	}
	return result
}

// Runs the plan once and returns with the child reaped, or with Not_Stopped.
// A second call returns Not_Run. run writes to the caller's descriptors and
// does not change signal handling. The caller has two duties:
// - ignore SIGPIPE, or a closed reader of its output ends the whole process;
// - not ignore SIGCHLD and let nothing else reap the child, or the result is
//   Not_Stopped.
run :: proc(plan: ^Plan, streams: Streams, cancel: ^Cancel) -> Result {
	if !plan.ready {return {}}
	plan.ready = false
	if cancelled(cancel) {return {outcome = .Cancelled}}
	if given, changed := changed_since(plan); changed {
		return {refusal = {.Changed, given}}
	}

	input := posix.FD(streams.input)
	lifted_input := false
	if input >= 0 && input < 3 {
		high, ok := lift(input)
		if !ok {return {outcome = .Launch_Failed}}
		input, lifted_input = high, true
	}
	defer if lifted_input {posix.close(input)}

	out_reader, out_writer, out_ok := make_pipe()
	if !out_ok {return {outcome = .Launch_Failed}}
	err_reader, err_writer, err_ok := make_pipe()
	if !err_ok {
		posix.close(out_reader)
		posix.close(out_writer)
		return {outcome = .Launch_Failed}
	}
	pid, spawned := spawn(plan, input, out_writer, err_writer)
	// The command holds the only writers, so the readers can end.
	posix.close(out_writer)
	posix.close(err_writer)
	if !spawned {
		posix.close(out_reader)
		posix.close(err_reader)
		return {outcome = .Launch_Failed}
	}

	now := time.tick_now()
	relays := [2]Relay {
		{reader = out_reader, sink = posix.FD(streams.output), buf = plan.out_buf, heard = now, open = true},
		{reader = err_reader, sink = posix.FD(streams.errors), buf = plan.err_buf, heard = now, open = true},
	}
	for &r in relays {
		st: posix.stat_t
		r.regular = posix.fstat(r.sink, &st) == .OK && posix.S_ISREG(st.st_mode)
	}
	result := supervise(plan, pid, &relays, cancel)
	close_reader(&relays[0])
	close_reader(&relays[1])
	if result.outcome == .Not_Stopped {plan.lost = true}
	return result
}
