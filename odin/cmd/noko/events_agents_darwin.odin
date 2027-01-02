#+build darwin
package main

// The launch grant, the run slots and the child processes of events that start
// agent workflows (docs/migration/noko-events-agents.md). Every child is its own
// durable catalog run. This file starts, watches and reaps them.

import "core:c"
import "core:crypto"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import evs "../../eventsserve"
import fr "../../flowrun"
import hookintake "../../hookintake"
import runhome "../../runhome"

foreign import ees_spawn_system "system:System"

// The same declarations as the other spawning hosts of this program.
@(default_calling_convention = "c")
foreign ees_spawn_system {
	@(private = "file", link_name = "posix_spawn")
	ees_posix_spawn :: proc(pid: ^c.int, path: cstring, actions: ^rawptr, attr: ^rawptr, argv: [^]cstring, envp: [^]cstring) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_init")
	ees_actions_init :: proc(actions: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_destroy")
	ees_actions_destroy :: proc(actions: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_adddup2")
	ees_actions_dup2 :: proc(actions: ^rawptr, from, to: c.int) -> c.int ---
	@(private = "file", link_name = "posix_spawn_file_actions_addopen")
	ees_actions_open :: proc(actions: ^rawptr, fd: c.int, path: cstring, flags: c.int, mode: u16) -> c.int ---
	@(private = "file", link_name = "posix_spawnattr_init")
	ees_attr_init :: proc(attr: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawnattr_destroy")
	ees_attr_destroy :: proc(attr: ^rawptr) -> c.int ---
	@(private = "file", link_name = "posix_spawnattr_setflags")
	ees_attr_flags :: proc(attr: ^rawptr, flags: c.short) -> c.int ---
}

// CLOEXEC_DEFAULT and SETPGROUP: the child inherits only what is named, and a
// terminal interrupt reaches only this process, which then cancels in order.
@(private = "file")
EES_SPAWN_FLAGS :: c.short(0x4000 | 0x0002)
@(private = "file")
EES_WNOHANG :: c.int(1)
@(private = "file")
EES_REQUEST_PREFIX :: ".agent-run."
@(private = "file")
EES_CONFIRM_LIMIT :: 15 * time.Second
EES_KILL_LIMIT :: 60 * time.Second
@(private = "file")
EES_POLL_WAIT_MS :: 20

Ees_Slot :: struct {
	pid:        i32, // zero when free
	run_id:     u64,
	tag:        u32, // the schedule that started it, zero for any other event
	cancelling: bool,
	since:      time.Tick, // of the cancel
}

Ees_Wait :: enum u8 {
	Running,
	Exited,
	Lost,
}

// The process calls of reaping and killing, and the age of a cancel. The zero
// value means the real processes; only tests replace them.
Ees_Child_Ops :: struct {
	// lifetime: owned by the test, which outlives every use of the agents.
	user:          rawptr,
	wait:          proc(user: rawptr, pid: i32, status: ^c.int, block: bool) -> Ees_Wait,
	kill:          proc(user: rawptr, pid: i32), // the group of the child and the child
	cancelled_for: proc(user: rawptr, since: time.Tick) -> time.Duration,
}

Ees_Launch_Point :: enum u8 {
	Reserved, // the run number is taken
	Prepared, // the first line is complete, nothing is written
	Published, // the line is durable, nothing is started
}

// Holds process ids, so it is never copied after ees_agents_prepare.
Ees_Agents :: struct {
	granted:     bool,
	verb:        evs.Verb,
	grant:       fr.Grant, // strings borrow argv, or the command arena for the model
	limit:       evs.Agent_Access,
	max_steps:   u32,
	deadline_ms: u64,
	home:        string, // the process HOME, command arena
	executable:  [1100]u8, // this program, NUL terminated
	slots:       [evs.MAX_AGENT_RUNS]Ees_Slot,
	tag:         u32, // given to the next spawn
	job_attempt: ^Topic_Job_Attempt, // borrowed synchronously by the selected offer
	// Only tests set these.
	// lifetime: hook_user is owned by the test and outlives the launch.
	launch_hook:   proc(user: rawptr, point: Ees_Launch_Point),
	hook_user:     rawptr,
	children:      Ees_Child_Ops,
}

ees_launch_point :: proc(a: ^Ees_Agents, point: Ees_Launch_Point) {
	if a.launch_hook != nil {
		a.launch_hook(a.hook_user, point)
	}
}

@(private = "file")
ees_child_ops :: proc(a: ^Ees_Agents) -> Ees_Child_Ops {
	if a.children.wait != nil {
		return a.children
	}
	return {
		wait = proc(_: rawptr, pid: i32, status: ^c.int, block: bool) -> Ees_Wait {
			return ees_wait_child(pid, status, block)
		},
		kill = proc(_: rawptr, pid: i32) {
			_ = posix.kill(posix.pid_t(-pid), .SIGKILL)
			_ = posix.kill(posix.pid_t(pid), .SIGKILL)
		},
		cancelled_for = proc(_: rawptr, since: time.Tick) -> time.Duration {
			return time.tick_since(since)
		},
	}
}

// A file that only its owner can change and that its owner can run.
@(private = "file")
ees_executable_usable :: proc(path: string, allocator: mem.Allocator) -> bool {
	name, err := strings.clone_to_cstring(path, allocator)
	if err != nil {
		return false
	}
	fd := posix.open(name, {.NOFOLLOW, .NONBLOCK, .CLOEXEC, .NOCTTY})
	if fd < 0 {
		return false
	}
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISREG(st.st_mode) || st.st_uid != posix.geteuid() {
		return false
	}
	return transmute(u16)st.st_mode & 0o022 == 0 && posix.access(name, {.X_OK}) == .OK
}

@(private = "file")
ees_directory_usable :: proc(path: string, allocator: mem.Allocator) -> bool {
	name, err := strings.clone_to_cstring(path, allocator)
	if err != nil {
		return false
	}
	fd := posix.open(name, {.DIRECTORY, .CLOEXEC})
	if fd < 0 {
		return false
	}
	posix.close(fd)
	return true
}

// Builds the grant in place from argv. exit is zero to continue, which includes
// "no grant". An empty reason with a nonzero exit was already explained.
ees_agents_prepare :: proc(a: ^Ees_Agents, opts: evs.Options, allocator: mem.Allocator) -> (reason: string, exit: int) {
	a^ = {}
	a.verb = opts.verb
	if !opts.grant.authorized {
		return "", 0
	}
	// The child closes every other descriptor, so it needs paths.
	if posix.getenv("NOKO_CATALOG_CONFIG_FD") != nil || posix.getenv("NOKO_CATALOG_STORE_FD") != nil {
		return "agent runs need catalog paths, not descriptors", 1
	}
	model := opts.grant.model
	if model == "" {
		model, exit = configured_model(.Claude_Code, allocator)
		if exit != 0 {
			return "", exit
		}
	}
	grant := fr.Grant{executable = opts.grant.claude, working_dir = opts.grant.workdir, home = opts.grant.home, model = model}
	if !fr.grant_valid(&grant) {
		return "incomplete launch grant", 2
	}
	// runhost repeats these checks in the child for every run.
	if !ees_executable_usable(grant.executable, allocator) || !ees_directory_usable(grant.working_dir, allocator) ||
	   !ees_directory_usable(grant.home, allocator) {
		return "the launch grant names an unusable path", 1
	}
	if records_owner_self_path(&a.executable) == "" {
		return "cannot resolve this program", 1
	}
	home, err := strings.clone(process_home(), allocator)
	if err != nil {
		return "out of memory", 1
	}
	a.home = home
	a.grant = grant
	a.limit = opts.grant.limit
	a.max_steps = opts.grant.max_steps
	a.deadline_ms = opts.grant.deadline_ms
	a.granted = true
	return "", 0
}

// A free slot, or -1.
ees_agents_free :: proc(a: ^Ees_Agents) -> int {
	for slot, i in a.slots {
		if slot.pid == 0 {
			return i
		}
	}
	return -1
}

ees_agents_active :: proc(a: ^Ees_Agents) -> int {
	n := 0
	for slot in a.slots {
		if slot.pid != 0 {
			n += 1
		}
	}
	return n
}

// Running runs of one schedule. Tag zero is no schedule.
ees_agents_tagged :: proc(a: ^Ees_Agents, tag: u32) -> u32 {
	n: u32
	for slot in a.slots {
		if tag != 0 && slot.pid != 0 && slot.tag == tag {
			n += 1
		}
	}
	return n
}

// True while a run of the schedule was not yet asked to stop.
ees_agents_uncancelled :: proc(a: ^Ees_Agents, tag: u32) -> bool {
	for slot in a.slots {
		if tag != 0 && slot.pid != 0 && slot.tag == tag && !slot.cancelling {
			return true
		}
	}
	return false
}

// Asks the running runs of one schedule to stop, once each, and never waits.
// ees_agents_reap kills a run that does not end in time.
ees_agents_cancel :: proc(a: ^Ees_Agents, tag: u32) {
	for &slot in a.slots {
		if tag == 0 || slot.pid == 0 || slot.tag != tag || slot.cancelling {
			continue
		}
		slot.cancelling, slot.since = true, time.tick_now()
		_ = posix.kill(posix.pid_t(slot.pid), .SIGTERM)
	}
}

@(private = "file")
ees_write_all :: proc(fd: posix.FD, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		remaining: int = len(data) - done // positive by the loop condition
		n := posix.write(fd, raw_data(data[done:]), c.size_t(remaining))
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		if n <= 0 {
			return false
		}
		done += int(n)
	}
	return true
}

// The request travels in a file that is unlinked before it is written. It never
// appears in an argument list, and a file cannot block on a child that does not
// read, as a pipe could.
@(private = "file")
ees_request_file :: proc(root_fd: i32, data: []u8) -> (posix.FD, bool) {
	raw: [16]u8
	crypto.rand_bytes(raw[:])
	name: [len(EES_REQUEST_PREFIX) + 2 * len(raw) + 1]u8
	at := copy(name[:], EES_REQUEST_PREFIX)
	digits := "0123456789abcdef"
	for b in raw {
		name[at] = digits[b >> 4]
		name[at + 1] = digits[b & 15]
		at += 2
	}
	path := cstring(raw_data(name[:]))
	fd := posix.openat(posix.FD(root_fd), path, {.CREAT, .EXCL, .RDWR, .CLOEXEC, .NOFOLLOW}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {
		return -1, false
	}
	if posix.unlinkat(posix.FD(root_fd), path, {}) != .OK || !ees_write_all(fd, data) || posix.lseek(fd, 0, .SET) != 0 {
		posix.close(fd)
		return -1, false
	}
	return fd, true
}

// Starts `noko events __agent-run` with the request on standard input, standard
// output discarded and standard error shared. The slot is taken on success.
ees_agents_spawn :: proc(a: ^Ees_Agents, slot: int, root_fd: i32, r: evs.Agent_Request, allocator: mem.Allocator) -> bool {
	if slot < 0 || slot >= len(a.slots) || a.slots[slot].pid != 0 {
		return false
	}
	// A request that is not whole starts no child.
	body := evs.writer(allocator, evs.MAX_AGENT_REQUEST_BYTES)
	evs.render_agent_request(&body, r)
	if body.failed {
		return false
	}
	fd, written := ees_request_file(root_fd, body.bytes[:])
	if !written {
		return false
	}
	defer posix.close(fd)
	actions, attr: rawptr
	if ees_actions_init(&actions) != 0 {
		return false
	}
	defer _ = ees_actions_destroy(&actions)
	if ees_attr_init(&attr) != 0 {
		return false
	}
	defer _ = ees_attr_destroy(&attr)
	// Duplicating standard error onto itself keeps it open in the child.
	if ees_attr_flags(&attr, EES_SPAWN_FLAGS) != 0 || ees_actions_dup2(&actions, c.int(fd), 0) != 0 ||
	   ees_actions_open(&actions, 1, "/dev/null", 1, 0) != 0 || ees_actions_dup2(&actions, 2, 2) != 0 {
		return false
	}
	path := cstring(raw_data(a.executable[:]))
	verb: cstring = evs.CHILD_VERB
	argv := [?]cstring{path, "events", verb, nil}
	pid: c.int
	if a.job_attempt != nil {
		Spawn :: struct {
			pid: ^c.int,
			path: cstring,
			actions, attr: ^rawptr,
			argv: [^]cstring,
		}
		// The adapter calls this only while the stack arguments are in scope.
		call := Spawn{&pid, path, &actions, &attr, raw_data(argv[:])}
		request := r
		if !topic_job_guard_spawn(a.job_attempt, &request, &call, proc(data: rawptr) -> bool {
			s := (^Spawn)(data)
			return ees_posix_spawn(s.pid, s.path, s.actions, s.attr, s.argv, posix.environ) == 0 && s.pid^ > 0
		}) {return false}
	} else if ees_posix_spawn(&pid, path, &actions, &attr, raw_data(argv[:]), posix.environ) != 0 || pid <= 0 {
		return false
	}
	a.slots[slot] = {pid = i32(pid), run_id = r.run_id, tag = a.tag}
	return true
}

@(private = "file")
ees_wait_child :: proc(pid: i32, status: ^c.int, block: bool) -> Ees_Wait {
	for {
		done := ro_waitpid(c.int(pid), status, 0 if block else EES_WNOHANG)
		if done == c.int(pid) {
			return .Exited
		}
		if done == 0 {
			return .Running
		}
		if posix.errno() != .EINTR {
			return .Lost
		}
	}
}

@(private = "file")
ees_say :: proc(a: ^Ees_Agents, run_id: u64, parts: ..string) {
	digits: [runhome.MAX_NAME]u8
	_ = ees_write(.Err, "noko: events ")
	_ = ees_write(.Err, evs.VERB_NAMES[a.verb])
	_ = ees_write(.Err, ": agent run ")
	_ = ees_write(.Err, runhome.number_text(run_id, &digits))
	for part in parts {
		_ = ees_write(.Err, part)
	}
	_ = ees_write(.Err, "\n")
}

// Frees the slot of a reaped child and reports how it ended.
@(private = "file")
ees_agents_ended :: proc(a: ^Ees_Agents, slot: int, status: c.int) {
	run_id := a.slots[slot].run_id
	a.slots[slot] = {}
	how := "failed"
	if status & 0x7f == 0 {
		switch (status >> 8) & 0xff {
		case 0:
			how = "completed or waiting"
		case 124:
			how = "timed out"
		case 130:
			how = "cancelled"
		}
	}
	digits: [runhome.MAX_NAME]u8
	ees_say(a, run_id, " ended: ", how, "; see: noko session show ", runhome.number_text(run_id, &digits))
}

// Kills the group of a child that did not stop, and reaps it.
@(private = "file")
ees_agents_kill :: proc(a: ^Ees_Agents, slot: int) {
	ops := ees_child_ops(a)
	pid := a.slots[slot].pid
	ees_say(a, a.slots[slot].run_id, " was killed; check for leftover agent processes")
	ops.kill(ops.user, pid)
	status: c.int
	if ops.wait(ops.user, pid, &status, true) == .Exited {
		ees_agents_ended(a, slot, status)
	} else {
		a.slots[slot] = {}
	}
}

// What the run folder says after the child is gone. A journal precedes every
// agent start, so a private folder without one means that no agent ran.
@(private = "file")
ees_evidence :: proc(a: ^Ees_Agents, run_id: u64) -> evs.Launch_Event {
	facts, failure := runhome.inspect(a.home, run_id)
	if failure.reason != .None {
		return .Uncertain
	}
	if facts.journal {
		return .Confirmed
	}
	if facts.present && facts.private {
		return .Absent
	}
	return .Uncertain
}

// Waits until the run is recorded or the child ended. Returns Confirmed, Absent
// or Uncertain. Absent is returned only for a reaped child.
ees_agents_confirm :: proc(a: ^Ees_Agents, slot: int) -> evs.Launch_Event {
	pid, run_id := a.slots[slot].pid, a.slots[slot].run_id
	if pid == 0 {
		return .Uncertain
	}
	status: c.int
	start := time.tick_now()
	for {
		switch ees_wait_child(pid, &status, false) {
		case .Exited:
			ees_agents_ended(a, slot, status)
			return ees_evidence(a, run_id)
		case .Lost:
			a.slots[slot] = {}
			return .Uncertain
		case .Running:
		}
		facts, failure := runhome.inspect(a.home, run_id)
		if failure.reason == .None && facts.journal {
			return .Confirmed
		}
		if hookintake.stop_requested() || time.tick_since(start) >= EES_CONFIRM_LIMIT {
			break
		}
		fr.darwin_wait(nil, EES_POLL_WAIT_MS)
	}
	_ = posix.kill(posix.pid_t(pid), .SIGTERM)
	start = time.tick_now()
	for time.tick_since(start) < EES_KILL_LIMIT {
		switch ees_wait_child(pid, &status, false) {
		case .Exited:
			ees_agents_ended(a, slot, status)
			return ees_evidence(a, run_id)
		case .Lost:
			a.slots[slot] = {}
			return .Uncertain
		case .Running:
		}
		fr.darwin_wait(nil, EES_POLL_WAIT_MS)
	}
	ees_agents_kill(a, slot)
	return ees_evidence(a, run_id)
}

// Reaps every ended child without waiting.
ees_agents_reap :: proc(a: ^Ees_Agents) {
	ops := ees_child_ops(a)
	for i in 0 ..< len(a.slots) {
		if a.slots[i].pid == 0 {
			continue
		}
		status: c.int
		switch ops.wait(ops.user, a.slots[i].pid, &status, false) {
		case .Exited:
			ees_agents_ended(a, i, status)
		case .Lost:
			a.slots[i] = {}
		case .Running:
			if a.slots[i].cancelling && ops.cancelled_for(ops.user, a.slots[i].since) >= EES_KILL_LIMIT {
				ees_agents_kill(a, i)
			}
		}
	}
}

// Returns only when every child is reaped. cancel, or a stop request while
// waiting, sends SIGTERM and after a bound kills.
ees_agents_finish :: proc(a: ^Ees_Agents, cancel: bool) {
	cancelling := false
	since: time.Tick
	for {
		ees_agents_reap(a)
		if ees_agents_active(a) == 0 {
			return
		}
		if !cancelling && (cancel || hookintake.stop_requested()) {
			cancelling = true
			since = time.tick_now()
			for slot in a.slots {
				if slot.pid != 0 && !slot.cancelling {
					_ = posix.kill(posix.pid_t(slot.pid), .SIGTERM)
				}
			}
		}
		if cancelling && time.tick_since(since) >= EES_KILL_LIMIT {
			for i in 0 ..< len(a.slots) {
				if a.slots[i].pid != 0 {
					ees_agents_kill(a, i)
				}
			}
			return
		}
		fr.darwin_wait(nil, EES_POLL_WAIT_MS)
	}
}
