#+test
#+build darwin
package tui

// The answer of the Needs You screen with a synthetic child in place of this
// program: no terminal, profile or store.

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import tc "../tuicontrol"

// What the source was asked, and the shell script it answers with.
// lifetime: owned by the test frame, which outlives the view that borrows it.
@(private = "file")
Answering :: struct {
	script: string,
	asked:  int,
	id:     [tc.SUBJECT_BYTES]u8,
	id_n:   int,
	stamp:  u64,
}

@(private = "file")
answer_command :: proc(user: rawptr, _: tc.Act, id: string, stamp: u64, _: string, a: mem.Allocator) -> (args: []string, ok: bool) {
	q := (^Answering)(user)
	q.asked += 1
	q.id_n = copy(q.id[:], id)
	q.stamp = stamp
	list, err := make([]string, 2, a)
	if err != nil {return}
	list[0], list[1] = "-c", q.script
	return list, true
}

@(private = "file")
Answer_Wait :: enum {Invalid, Pending, Ready, Interrupted, Lost, Error, Expired}

@(private = "file")
Answer_Probe :: struct {
	waits, signals, interrupts, clock_reads: int,
	clock_probes: int, // zero selects the monotonic clock
	clock_start: time.Tick,
	forbidden_signal: posix.pid_t,
}

@(private = "file")
answer_owned :: proc(child: ^Child, owned: posix.pid_t) -> bool {
	return child.live && owned > 0 && child.pid == owned
}

// Only the synchronous fixture and the adapter can wait for these children.
@(private = "file")
answer_probe :: proc(child: ^Child, owned: ^posix.pid_t, probe: ^Answer_Probe, observe: bool, stopped := false) -> Answer_Wait {
	probe.waits += 1
	if !answer_owned(child, owned^) {return .Invalid}
	if probe.interrupts > 0 {
		probe.interrupts -= 1
		return .Interrupted
	}
	pid := owned^
	if observe {
		info: posix.siginfo_t
		event := posix.Wait_Flags{.STOPPED} if stopped else posix.Wait_Flags{.EXITED}
		if posix.waitid(.P_PID, posix.id_t(pid), &info, event | {.NOWAIT, .NOHANG}) == 0 {
			if info.si_pid == pid {return .Ready}
			if info.si_pid == 0 {return .Pending}
			return .Error
		}
	} else {
		status: i32
		waited := posix.waitpid(pid, &status, {.NOHANG})
		if waited == pid {
			owned^ = 0
			return .Ready
		}
		if waited == 0 {return .Pending}
		if waited > 0 {return .Error}
	}
	err := posix.errno()
	if err == .EINTR {return .Interrupted}
	if err == .ECHILD {
		owned^ = 0
		return .Lost
	}
	return .Error
}

@(private = "file")
answer_elapsed :: proc(start: time.Tick, budget: time.Duration, probe: ^Answer_Probe) -> time.Duration {
	if probe.clock_probes == 0 {return time.tick_since(start)}
	probe.clock_reads += 1
	now := probe.clock_start
	if probe.clock_reads > probe.clock_probes {now = time.tick_add(now, budget)}
	return time.tick_diff(start, now)
}

@(private = "file")
answer_wait :: proc(child: ^Child, owned: ^posix.pid_t, probe: ^Answer_Probe, start: time.Tick, budget: time.Duration, observe: bool, stopped := false) -> Answer_Wait {
	if !answer_owned(child, owned^) {return .Invalid}
	for answer_elapsed(start, budget, probe) < budget {
		result := answer_probe(child, owned, probe, observe, stopped)
		if result == .Interrupted {continue}
		if result != .Pending {return result}
		time.sleep(time.Millisecond)
	}
	return .Expired
}

@(private = "file")
answer_signal :: proc(child: ^Child, owned: posix.pid_t, probe: ^Answer_Probe) -> posix.Errno {
	probe.signals += 1
	if !answer_owned(child, owned) || owned == probe.forbidden_signal {return .EINVAL}
	if posix.kill(owned, .SIGKILL) == .OK {return .NONE}
	return posix.errno()
}

@(private = "file")
answer_cleanup :: proc(t: ^testing.T, child: ^Child, owned: ^posix.pid_t, probe: ^Answer_Probe) {
	defer child_leave(child)
	if owned^ == 0 {return}
	start := time.tick_now()
	signaled := false
	for time.tick_since(start) < 2 * time.Second {
		result := answer_probe(child, owned, probe, false)
		#partial switch result {
		case .Ready: return
		case .Interrupted: continue
		case .Pending:
			if !signaled {
				err := answer_signal(child, owned^, probe)
				if err == .EINTR {continue}
				if !testing.expect(t, err == .NONE || err == .ESRCH) {return}
				signaled = true
			}
			time.sleep(time.Millisecond)
		case:
			testing.expectf(t, false, "answer cleanup failed: %v", result)
			return
		}
	}
	testing.expect(t, false, "answer cleanup deadline expired")
}

// Repeated interruptions consume the original budget.
@(private = "file")
answer_interruption_expires :: proc(t: ^testing.T, child: ^Child, owned: ^posix.pid_t, start: time.Tick, observe: bool) -> bool {
	probe := Answer_Probe{interrupts = 3, clock_probes = 2, clock_start = start}
	result := answer_wait(child, owned, &probe, start, time.Second, observe)
	return testing.expect(t, result == .Expired && probe.waits == 2 && probe.interrupts == 1 && probe.clock_reads == 3)
}

// Run the same steal, observer and cleanup against controlled refusal and hang.
@(private = "file")
answer_wait_controls :: proc(t: ^testing.T) {
	for refused in ([2]bool{true, false}) {
		child: Child
		owned: posix.pid_t
		probe: Answer_Probe
		defer answer_cleanup(t, &child, &owned, &probe)
		program: cstring = "/nonexistent/noko-answer" if refused else "/bin/sleep"
		started := child_start({"30"}, &child, program)
		if started {owned = child.pid}
		if !testing.expect_value(t, started, !refused) {return}
		start := time.tick_now()
		if refused {
			testing.expect_value(t, answer_wait(&child, &owned, &probe, start, time.Second, false), Answer_Wait.Invalid)
			answer_cleanup(t, &child, &owned, &probe)
			testing.expect(t, probe.waits == 0 && probe.signals == 0)
			continue
		}
		if !testing.expect(t, answer_probe(&child, &owned, &probe, false) == .Pending) {return}
		if !testing.expect_value(t, answer_wait(&child, &owned, &probe, start, 0, false), Answer_Wait.Expired) {return}
		pid := owned
		answer_cleanup(t, &child, &owned, &probe)
		testing.expect(t, probe.signals == 1 && owned == 0 && !child.live && child.err == -1)
		if testing.expect(t, pid > 0) {
			status: i32
			waited := posix.waitpid(pid, &status, {.NOHANG})
			err := posix.errno()
			testing.expect(t, waited < 0 && err == .ECHILD)
		}
	}
	child: Child
	owned: posix.pid_t
	probe: Answer_Probe
	defer answer_cleanup(t, &child, &owned, &probe)
	if !testing.expect(t, child_start({"-c", "exit 0"}, &child, "/bin/sh")) {return}
	owned = child.pid
	external := owned
	start := time.tick_now()
	if !testing.expect_value(t, answer_wait(&child, &external, &probe, start, 10 * time.Second, false), Answer_Wait.Ready) {return}
	// Simulate the adapter not yet knowing that the external waiter reaped it.
	probe.forbidden_signal = owned
	testing.expect(t, child.live && external == 0)
	testing.expect_value(t, answer_wait(&child, &owned, &probe, start, 10 * time.Second, true), Answer_Wait.Lost)
	testing.expect_value(t, owned, posix.pid_t(0))
	answer_cleanup(t, &child, &owned, &probe)
	testing.expect(t, probe.signals == 0 && !child.live && child.err == -1)
}

// Two answers that have ended are reaped by one poll, in both orders, while a
// third still runs. A later success must not replace the failure.
@(private = "file")
a_failure_is_kept_over_a_later_success :: proc(t: ^testing.T) {
	Order :: struct {
		scripts: [3]string,
		says:    string,
	}
	FAIL :: "echo grant refused >&2; exit 3"
	LIVE :: "exec sleep 30"
	orders := [3]Order {
		{{FAIL, "exit 0", LIVE}, PEER_PENDING + "answer: grant refused"},
		{{"exit 0", FAIL, LIVE}, PEER_PENDING + "answer: grant refused"},
		{{FAIL, FAIL, LIVE}, MORE_FAILED + PEER_PENDING + "answer: grant refused"},
	}
	ids := [3]string{"7", "8", "9"}
	for order in orders {
		v, alloc_err := new(Desk_View)
		if !testing.expect(t, alloc_err == nil && v != nil) {return}
		defer free(v)
		owned: [tc.DESK_CHILDREN]posix.pid_t
		probe: Answer_Probe
		defer for &child, i in v.children {answer_cleanup(t, &child, &owned[i], &probe)}
		start := time.tick_now()
		asked: Answering
		v.source = {user = &asked, command = answer_command}
		v.program = "/bin/sh"
		for script, i in order.scripts {
			asked.script = script
			subject, made := tc.subject_make(ids[i], 42)
			testing.expect(t, made)
			testing.expect(t, tc.desk_arm(&v.core, .Answer_Yes, subject, true, true))
			tc.desk_drawn(&v.core, true)
			desk_commit(v, true)
			for child, slot in v.children {
				if child.live && owned[slot] == 0 {owned[slot] = child.pid}
			}
			if !testing.expect(t, answer_owned(&v.children[i], owned[i]), script) {return}
		}
		// The peer remains pending after one real nonconsuming observation.
		peer := &v.children[2]
		pending := Answer_Probe{clock_probes = 1, clock_start = start}
		if !testing.expect_value(t, answer_wait(peer, &owned[2], &pending, start, time.Second, true), Answer_Wait.Expired) {return}
		if !testing.expect(t, pending.waits == 1 && pending.clock_reads == 2) {return}
		if !answer_interruption_expires(t, peer, &owned[2], start, true) {return}
		// Both have exited and neither is reaped yet.
		probe.interrupts = 1
		for i in 0 ..< 2 {
			if !testing.expect_value(t, answer_wait(&v.children[i], &owned[i], &probe, start, 10 * time.Second, true), Answer_Wait.Ready) {return}
		}
		testing.expect(t, desk_children(v))
		for child, i in v.children {
			if !child.live {owned[i] = 0}
		}
		testing.expect(t, !v.children[0].live)
		testing.expect(t, !v.children[1].live)
		testing.expect(t, v.children[2].live)
		testing.expect_value(t, v.core.children[0].act, tc.Act.None)
		testing.expect_value(t, v.core.children[1].act, tc.Act.None)
		testing.expect_value(t, v.core.children[2].act, tc.Act.Answer_Yes)
		testing.expect_value(t, desk_status(v), order.says)
		testing.expect_value(t, asked.asked, 3)
		testing.expect_value(t, answer_probe(peer, &owned[2], &probe, true), Answer_Wait.Pending)
		answer_cleanup(t, peer, &owned[2], &probe)
		testing.expect(t, probe.signals == 1 && owned[2] == 0 && !peer.live && peer.err == -1)
	}
}

@(test)
an_answer_is_sent_only_when_its_child_ends_well :: proc(t: ^testing.T) {
	a_failure_is_kept_over_a_later_success(t)
	answer_wait_controls(t)
	Row :: struct {
		script:  string,
		program: cstring,
		stolen:  bool, // another waiter reaps the child first
		says:    string,
	}
	UNKNOWN :: "answer: the result is unknown; see the list"
	rows := [6]Row {
		{"exit 1", "/bin/sh", false, "answer: failed with status 1; see the list"},
		{"echo half done >&2; kill -KILL $$", "/bin/sh", false, UNKNOWN},
		{"exit 0", "/bin/sh", true, UNKNOWN},
		{"echo grant refused >&2; exit 3", "/bin/sh", false, "answer: grant refused"},
		{"exit 0", "/bin/sh", false, ANSWER_SENT},
		{"exit 0", "/nonexistent/noko-answer", false, ""},
	}
	for row in rows {
		v, alloc_err := new(Desk_View)
		if !testing.expect(t, alloc_err == nil && v != nil) {return}
		defer free(v)
		owned: [tc.DESK_CHILDREN]posix.pid_t
		probe: Answer_Probe
		defer for &child, i in v.children {answer_cleanup(t, &child, &owned[i], &probe)}
		start := time.tick_now()
		child := &v.children[0]
		asked := Answering{script = row.script}
		v.source = {user = &asked, command = answer_command}
		v.program = row.program
		subject, made := tc.subject_make("7", 42)
		testing.expect(t, made)
		// The decision the operator takes: arm, see the whole prompt, confirm.
		testing.expect(t, tc.desk_arm(&v.core, .Answer_Yes, subject, true, true))
		tc.desk_drawn(&v.core, true)
		desk_commit(v, true)
		for slot, i in v.children {
			if slot.live {owned[i] = slot.pid}
		}
		testing.expect_value(t, asked.asked, 1)
		testing.expect_value(t, string(asked.id[:asked.id_n]), "7")
		testing.expect_value(t, asked.stamp, u64(42))

		refused := row.says == ""
		if refused {
			testing.expect(t, !v.children[0].live)
			testing.expect_value(t, v.core.notice, tc.Desk_Notice.Not_Started)
			testing.expect_value(t, v.core.children[0].act, tc.Act.None)
			testing.expect_value(t, desk_status(v), "")
			continue
		}
		if !testing.expect(t, answer_owned(child, owned[0])) {return}
		testing.expect_value(t, desk_status(v), ANSWER_PENDING)
		// Moving on does not end the pending state.
		desk_quiet(v)
		testing.expect_value(t, desk_status(v), ANSWER_PENDING)
		if row.stolen {
			if !answer_interruption_expires(t, child, &owned[0], start, false) {return}
			probe.interrupts = 1
			pid := owned[0]
			if !testing.expect_value(t, answer_wait(child, &owned[0], &probe, start, 30 * time.Second, false), Answer_Wait.Ready) {return}
			probe.forbidden_signal = pid
		}
		v.stale = false
		for child.live && time.tick_since(start) < 30 * time.Second {
			desk_children(v)
			for slot, i in v.children {
				if !slot.live {owned[i] = 0}
			}
			if !child.live {break}
			time.sleep(time.Millisecond)
		}
		if !testing.expect(t, !child.live, row.script) {return}
		testing.expect_value(t, child.err, posix.FD(-1))
		if row.stolen {
			answer_cleanup(t, child, &owned[0], &probe)
			testing.expect_value(t, probe.signals, 0)
		}
		testing.expect_value(t, desk_status(v), row.says)
		testing.expect(t, strings.contains(row.says, "answer sent") == (row.says == ANSWER_SENT))
		testing.expect_value(t, v.core.children[0].act, tc.Act.None)
		testing.expect(t, v.stale)
		desk_children(v)
		testing.expect_value(t, asked.asked, 1)
	}
}

@(private = "file")
Refresh_Recording :: struct {
	command: Answering,
	answers: Desk_Answers,
	lists, details: int,
	now: i64,
	fail_list: bool,
	first_stamp: u64,
	peer_stamp: u64,
}

@(private = "file")
refresh_list :: proc(user: rawptr, _: Desk_Screen, _: string, answers: Desk_Answers, a: mem.Allocator) -> ([]Desk_Row, string, bool) {
	read := (^Refresh_Recording)(user)
	read.lists += 1
	read.answers = answers
	if read.fail_list {return nil, "", false}
	rows, err := make([]Desk_Row, 3, a)
	if err != nil {return nil, "", false}
	n := 0
	for id, i in ([3]string{"7", "8", "9"}) {
		if desk_answer_pending(answers, id) {continue}
		stamp := [3]u64{read.first_stamp, 42, read.peer_stamp}[i]
		rows[n] = {kind = .Question, id = id, stamp = stamp, eligible = true}
		n += 1
	}
	return rows[:n], "", true // safety: the list arena owns the backing array.
}

@(private = "file")
refresh_detail :: proc(user: rawptr, _: Desk_Row, _: mem.Allocator) -> (string, bool) {
	(^Refresh_Recording)(user).details += 1
	return "Proceed?", true
}

@(private = "file")
refresh_command :: proc(user: rawptr, act: tc.Act, id: string, stamp: u64, message: string, a: mem.Allocator) -> ([]string, bool) {
	return answer_command(&(^Refresh_Recording)(user).command, act, id, stamp, message, a)
}

@(private = "file")
refresh_now :: proc(user: rawptr) -> i64 {
	return (^Refresh_Recording)(user).now
}

@(test)
desk_refresh_fences_live_answers :: proc(t: ^testing.T) {
	read := Refresh_Recording{first_stamp = 42, peer_stamp = 42}
	h := Host{user = &read, now = refresh_now}
	v, err := new(Desk_View)
	if !testing.expect(t, err == nil) {return}
	defer free(v)
	defer for i in 0 ..< 2 {
		virtual.arena_destroy(&v.arenas[i])
		virtual.arena_destroy(&v.held[i])
	}
	v.source = {user = &read, permitted = true, list = refresh_list, detail = refresh_detail, command = refresh_command}
	v.first, v.screen = .Needs_You, .Needs_You
	v.program = "/bin/sh"
	owned: [tc.DESK_CHILDREN]posix.pid_t
	probe: Answer_Probe
	defer for &child, i in v.children {answer_cleanup(t, &child, &owned[i], &probe)}
	start := time.tick_now()

	desk_refresh(v)
	desk_open(v)
	if !testing.expect(t, v.open && v.whole && read.details == 1) {return}
	desk_ask(v, .Yes)
	tc.desk_drawn(&v.core, true)
	// The child stops itself before doing work. Only this test can resume it.
	read.command.script = "kill -STOP $$; echo grant refused >&2; exit 3"
	desk_commit(v, true)
	owned[0] = v.children[0].pid
	if !testing.expect_value(t, answer_wait(&v.children[0], &owned[0], &probe, start, 10 * time.Second, true, stopped = true), Answer_Wait.Ready) {return}

	first, _ := tc.subject_make("7", 42)
	second, _ := tc.subject_make("8", 42)
	expected := Desk_Answers{0 = first}
	read.fail_list = true
	testing.expect(t, desk_update(h, v) && v.unread)
	testing.expect(t, read.lists == 2 && read.answers == expected && len(v.rows) == 3)
	// A different stamp still aliases the owner. The retained text remains
	// whole after the failed list, so eligibility itself must fence the answer.
	v.row.stamp += 1
	desk_ask(v, .No)
	testing.expect_value(t, v.core.phase, tc.Desk_Phase.Idle)
	tc.desk_drawn(&v.core, true)
	desk_commit(v, true)
	testing.expect_value(t, read.command.asked, 1)
	desk_go_back(v)
	desk_open(v)
	testing.expect(t, !v.open && !v.whole && read.details == 1)

	v.list.selected = 1
	desk_open(v)
	if !testing.expect(t, v.open && v.row.id == "8") {return}
	desk_ask(v, .No)
	tc.desk_drawn(&v.core, true)
	read.command.script = "kill -STOP $$; exit 0"
	desk_commit(v, true)
	owned[1] = v.children[1].pid
	if !testing.expect_value(t, answer_wait(&v.children[1], &owned[1], &probe, start, 10 * time.Second, true, stopped = true), Answer_Wait.Ready) {return}
	testing.expect_value(t, v.core.children[1].act, tc.Act.Answer_No)

	// Use a send with an identical id to make inclusion observable.
	v.topic_n = copy(v.topic[:], "9")
	v.message_n = copy(v.message[:], "hello")
	desk_submit(v, true)
	owned[2] = v.children[2].pid
	if !testing.expect_value(t, answer_wait(&v.children[2], &owned[2], &probe, start, 10 * time.Second, true, stopped = true), Answer_Wait.Ready) {return}
	testing.expect_value(t, v.core.children[2].act, tc.Act.Send)

	read.fail_list = false
	expected[1] = second
	testing.expect(t, desk_update(h, v))
	testing.expect(t, read.lists == 3 && read.answers == expected && desk_find(v.rows, "9") == 0)
	read.peer_stamp = 43
	_ = desk_handle(v, .Refresh, .Other, false, true, true)
	testing.expect(t, desk_update(h, v))
	if !testing.expect(t, len(v.rows) == 1 && v.rows[0].id == "9") {return}
	testing.expect(t, read.lists == 4 && read.answers == expected && v.rows[0].stamp == 43)
	read.peer_stamp = 44
	read.now = DESK_POLL_MS - 1
	testing.expect(t, !desk_update(h, v) && read.lists == 4)
	read.now += 1
	testing.expect(t, desk_update(h, v))
	testing.expect(t, read.lists == 5 && read.answers == expected && v.rows[0].stamp == 44)

	if !testing.expect(t, answer_owned(&v.children[0], owned[0]) && posix.kill(owned[0], .SIGCONT) == .OK) {return}
	if !testing.expect_value(t, answer_wait(&v.children[0], &owned[0], &probe, start, 10 * time.Second, true), Answer_Wait.Ready) {return}
	read.first_stamp = 43
	updated := desk_update(h, v)
	if !v.children[0].live {owned[0] = 0}
	expected[0] = {}
	testing.expect(t, updated && read.lists == 6 && read.answers == expected)
	testing.expect_value(t, desk_status(v), PEER_PENDING + "answer: grant refused")
	index := desk_find(v.rows, "7")
	if !testing.expect(t, index >= 0 && desk_find(v.rows, "8") < 0 && desk_find(v.rows, "9") >= 0) {return}
	v.list.selected = index
	desk_open(v)
	if !testing.expect(t, v.open && v.whole && v.row.id == "7" && v.row.stamp == 43) {return}
	desk_ask(v, .Yes)
	tc.desk_drawn(&v.core, true)
	read.first_stamp += 1
	read.now += DESK_POLL_MS
	testing.expect(t, desk_update(h, v))
	testing.expect(t, v.row.stamp == 44 && v.whole && v.core.phase == .Idle && v.core.notice == .Changed)

	desk_ask(v, .Yes)
	tc.desk_drawn(&v.core, true)
	v.program = "/nonexistent/noko-answer"
	desk_commit(v, true)
	testing.expect(t, !v.children[0].live && v.core.children[0].act == .None)
	testing.expect(t, desk_update(h, v) && read.answers == expected)

	desk_ask(v, .Yes)
	tc.desk_drawn(&v.core, true)
	v.program = "/bin/sh"
	read.command.script = "exit 0"
	desk_commit(v, true)
	owned[0] = v.children[0].pid
	if !testing.expect_value(t, answer_wait(&v.children[0], &owned[0], &probe, start, 10 * time.Second, true), Answer_Wait.Ready) {return}
	updated = desk_update(h, v)
	if !v.children[0].live {owned[0] = 0}
	testing.expect(t, updated && !v.children[0].live && read.answers == expected)
}
