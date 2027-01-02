#+test
#+build darwin
package topics_screen

// Tests 1 to 13 of docs/migration/noko-app-topics.md, section 10. Expected
// values are written by hand. For the mutation controls, only
// parts_read_on_change counts board calls after the first read and asserts that
// a pass publishes nothing, only the two line tests assert header counts, only
// lost_agent and native_store depend on a lost owner, and only act_resolves
// cancels an agent that is not the first.

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

import appmodel "../../appmodel"
import appservice "../../appservice"
import delegate "../../delegate"
import delegatestore "../../delegate/store"
import tp "../../topics"
import ts "../../topics/store"
import wb "../../workboard"

@(private)
Fake :: struct {
	topics:      [dynamic]Topic_In,
	board:       [dynamic]Task_In,
	agents:      [dynamic]Agent_In, // newest first
	stamps:      [Part]Stamp,
	results:     [Part]Part_Result,
	why:         string, // for .Failed
	calls:       [Part]int,
	lost_id:     string,
	owner_calls: int,
	cancels:     int,
	cancelled:   string,
	cancel_code: Act_Code,
	pauses:      int,
	paused:      string,
	pause_to:    bool,
	pause_code:  Act_Code,
}

@(private)
fake_stamp :: proc(user: rawptr, home: string, part: Part) -> Stamp {
	return (^Fake)(user).stamps[part]
}

@(private)
fake_answer :: proc(f: ^Fake, part: Part, why: ^appmodel.Problem) -> Part_Result {
	f.calls[part] += 1
	if f.results[part] == .Failed {appmodel.problem_set(why, f.why)}
	return f.results[part]
}

@(private)
fake_topics :: proc(user: rawptr, home: string, a: mem.Allocator, out: ^[]Topic_In, why: ^appmodel.Problem) -> Part_Result {
	f := (^Fake)(user)
	result := fake_answer(f, .Topics, why)
	if result != .Read {return result}
	list, err := make([]Topic_In, len(f.topics), a)
	if err != nil {return .Failed}
	copy(list, f.topics[:])
	out^ = list
	return .Read
}

@(private)
fake_board :: proc(user: rawptr, home: string, a: mem.Allocator, out: ^[]Task_In, why: ^appmodel.Problem) -> Part_Result {
	f := (^Fake)(user)
	result := fake_answer(f, .Board, why)
	if result != .Read {return result}
	list, err := make([]Task_In, len(f.board), a)
	if err != nil {return .Failed}
	copy(list, f.board[:])
	out^ = list
	return .Read
}

@(private)
fake_agents :: proc(user: rawptr, home: string, a: mem.Allocator, out: ^[]Agent_In, more: ^bool, why: ^appmodel.Problem) -> Part_Result {
	f := (^Fake)(user)
	result := fake_answer(f, .Agents, why)
	if result != .Read {return result}
	list, err := make([]Agent_In, len(f.agents), a)
	if err != nil {return .Failed}
	copy(list, f.agents[:])
	out^ = list
	return .Read
}

@(private)
fake_owner :: proc(user: rawptr, home, id: string) -> Owner {
	f := (^Fake)(user)
	f.owner_calls += 1
	return .Lost if id == f.lost_id else .Alive
}

@(private)
fake_cancel :: proc(user: rawptr, home, id: string) -> Act_Code {
	f := (^Fake)(user)
	f.cancels += 1
	f.cancelled = id
	return f.cancel_code
}

@(private)
fake_pause :: proc(user: rawptr, home, topic: string, pause: bool) -> Act_Code {
	f := (^Fake)(user)
	f.pauses += 1
	f.paused, f.pause_to = topic, pause
	return f.pause_code
}

@(private)
store_of :: proc(f: ^Fake) -> Store {
	return {
		user   = f,
		stamp  = fake_stamp,
		topics = fake_topics,
		board  = fake_board,
		agents = fake_agents,
		owner  = fake_owner,
		cancel = fake_cancel,
		pause  = fake_pause,
	}
}

@(private)
fake_done :: proc(f: ^Fake) {
	delete(f.topics)
	delete(f.board)
	delete(f.agents)
}

// Makes the next read of a part see a changed file.
@(private)
touch :: proc(f: ^Fake, part: Part) {
	f.stamps[part].present = true
	f.stamps[part].size += 1
}

@(private)
Read :: struct {
	status:  appmodel.Read_Status,
	data:    ^Data, // nil unless published
	problem: appmodel.Problem,
}

@(private)
read :: proc(r: ^Reader, full := false) -> (out: Read) {
	draft := appmodel.Draft{allocator = context.temp_allocator}
	out.status = reader_read(r, full, nil, &draft, &out.problem)
	if out.status == .Published {out.data = (^Data)(draft.data)}
	return
}

// False with nothing left to close.
@(private)
opened :: proc(t: ^testing.T, f: ^Fake) -> (^Reader, bool) {
	r, ok := reader_open(store_of(f), "/home", context.allocator)
	return r, testing.expect(t, ok && r != nil)
}

// Appends a fixture whole, or says that it could not.
@(private)
added :: proc(list: ^[dynamic]$T, items: ..T) -> bool {
	before := len(list^)
	n, err := append(list, ..items)
	return err == nil && n == len(items) && len(list^) == before + len(items)
}

// The lines of a topic as text: "H<group>=<count>", "T<index>", "A<index>".
@(private)
line_text :: proc(lines: []Line, headers := true) -> string {
	b := strings.builder_make(context.temp_allocator)
	for line in lines {
		switch line.kind {
		case .Header:
			if headers {
				fmt.sbprintf(&b, "H%v=%d;", line.group, line.value)
			} else {
				fmt.sbprintf(&b, "H%v;", line.group)
			}
		case .Task: fmt.sbprintf(&b, "T%d;", line.value)
		case .Agent: fmt.sbprintf(&b, "A%d;", line.value)
		}
	}
	return strings.to_string(b)
}

// ---- 1: grouping against a plain filter --------------------------------------

@(private = "file")
Sample :: struct {
	topic:  int,
	agent:  bool,
	status: wb.Status,
	state:  delegate.State,
	lost:   bool,
}

// Written by hand, not with the code under test.
@(private = "file")
group_of_sample :: proc(s: Sample) -> Group {
	if s.agent {
		if (s.state == .Queued || s.state == .Starting || s.state == .Running) && !s.lost {return .Working}
		return .Finished
	}
	switch s.status {
	case .Proposed: return .Proposed
	case .Backlog: return .Backlog
	case .Todo: return .Todo
	case .In_Progress: return .In_Progress
	case .Waiting_User: return .Waiting_User
	case .Pending_Review: return .Pending_Review
	case .Approved_For_Merge: return .Approved_For_Merge
	case .Verifying_Integration: return .Verifying_Integration
	case .Blocked: return .Blocked
	case .Done: return .Done
	case .Cancelled: return .Cancelled
	}
	return .Proposed
}

@(private = "file")
check_lines :: proc(t: ^testing.T, samples: []Sample, topic_count: int, scratch: ^virtual.Arena) {
	virtual.arena_free_all(scratch)
	a := virtual.arena_allocator(scratch)
	names := [3]string{"topic:a", "topic:b", "topic:c"}
	stored := [3]Topic_In{{id = "topic:a"}, {id = "topic:b"}, {id = "topic:c"}}
	tasks := make([dynamic]Task_In, a)
	agents := make([dynamic]Agent_In, a)
	// Index of each sample among its own kind.
	index := make([]int, len(samples), a)
	for s, i in samples {
		if s.agent {
			index[i] = len(agents)
			if !testing.expect(t, added(&agents, Agent_In{id = fmt.aprintf("agent-%d", i, allocator = a), topic = names[s.topic], state = s.state, lost = s.lost})) {return}
		} else {
			index[i] = len(tasks)
			if !testing.expect(t, added(&tasks, Task_In{id = u64(i + 1), topic = names[s.topic], title = "t", kind = .Task, status = s.status})) {return}
		}
	}
	data: Data
	if !testing.expect(t, assemble(&data, stored[:topic_count], tasks[:], agents[:], false, a, a)) {return}
	if !testing.expect_value(t, len(data.topics), topic_count) {return}
	for row, topic in data.topics {
		want := strings.builder_make(a)
		for group in Group {
			count := 0
			for s in samples {
				if s.topic == topic && group_of_sample(s) == group {count += 1}
			}
			if count == 0 {continue}
			fmt.sbprintf(&want, "H%v=%d;", group, count)
			for s, i in samples {
				if s.topic != topic || group_of_sample(s) != group {continue}
				fmt.sbprintf(&want, "%s%d;", "A" if s.agent else "T", index[i])
			}
		}
		testing.expect_value(t, line_text(row.lines), strings.to_string(want))
	}
}

@(test)
lines_match_filter :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {testing.fail_now(t, "no arena")}
	defer virtual.arena_destroy(&arena)
	// All assignments of five entries to two topics and two groups.
	for code in 0 ..< 1024 {
		samples: [5]Sample
		rest := code
		for &s in samples {
			d := rest % 4
			rest /= 4
			s = {topic = d / 2, status = .Todo if d % 2 == 0 else .Done}
		}
		check_lines(t, samples[:], 2, &arena)
		free_all(context.temp_allocator)
	}
	// Seeded larger cases with every status and both kinds.
	seed := u64(12345)
	next :: proc(seed: ^u64, n: int) -> int {
		seed^ = seed^ * 6364136223846793005 + 1442695040888963407
		return int((seed^ >> 33) % u64(n))
	}
	for _ in 0 ..< 200 {
		samples: [40]Sample
		n := next(&seed, 41)
		for &s in samples[:n] {
			s.topic = next(&seed, 3)
			s.agent = next(&seed, 3) == 0
			s.status = wb.Status(next(&seed, 11))
			// The eight states of odin/delegate.
			s.state = delegate.State(next(&seed, 8))
			s.lost = next(&seed, 4) == 0
		}
		check_lines(t, samples[:n], 3, &arena)
		free_all(context.temp_allocator)
	}
}

// ---- 2: a hand-written case --------------------------------------------------

@(test)
lines_values :: proc(t: ^testing.T) {
	stored := []Topic_In{{id = "topic:side", title = "Side"}}
	tasks := []Task_In {
		{id = 1, topic = "topic:side", title = "side", kind = .Topic, status = .Backlog},
		{id = 2, topic = "topic:side", title = "Docs", kind = .Folder, status = .Todo},
		{id = 3, public = "p3", topic = "topic:side", title = "Write the guide", kind = .Task, status = .Todo},
		{id = 4, topic = "topic:side", title = "Ship it", kind = .Task, status = .Done},
		{id = 5, topic = "topic:side", title = "Big", kind = .Project, status = .In_Progress},
	}
	agents := []Agent_In {
		{id = "new", topic = "topic:side", state = .Running},
		{id = "mid", topic = "topic:side", state = .Queued},
		{id = "old", topic = "topic:side", state = .Completed},
	}
	data: Data
	if !testing.expect(t, assemble(&data, stored, tasks, agents, false, context.temp_allocator, context.temp_allocator)) {return}
	if !testing.expect_value(t, len(data.topics), 1) {return}
	// The anchor is left out, so the folder is task 0.
	if !testing.expect_value(t, len(data.tasks), 4) {return}
	testing.expect_value(
		t,
		line_text(data.topics[0].lines),
		"HWorking=2;A0;A1;HTodo=2;T0;T1;HIn_Progress=1;T3;HDone=1;T2;HFinished=1;A2;",
	)
	testing.expect_value(t, data.open, 1)
	testing.expect_value(t, data.topics[0].open, 1)
	testing.expect_value(t, data.topics[0].working, 2)
	if !testing.expect_value(t, len(data.working), 2) {return}
	testing.expect_value(t, data.menu_n, 2)
	testing.expect_value(t, data.working[0], i32(0))
	testing.expect_value(t, data.working[1], i32(1))
	testing.expect_value(t, data.topics[0].title, "Side")
	testing.expect_value(t, data.tasks[1].public, "p3")
}

// ---- 3: keys -----------------------------------------------------------------

@(test)
key_vector :: proc(t: ^testing.T) {
	// FNV-1a of "a" is af63dc4c8601ec8c; the key keeps the low 56 bits.
	testing.expect_value(t, key_of("a"), u64(0x63dc4c8601ec8c))
	agents := []Agent_In{{id = "same", topic = "topic:x"}, {id = "same", topic = "topic:x"}}
	data: Data
	if !testing.expect(t, assemble(&data, nil, nil, agents, false, context.temp_allocator, context.temp_allocator)) {return}
	if !testing.expect_value(t, len(data.agents), 2) {return}
	testing.expect(t, data.agents[0].key != 0)
	testing.expect_value(t, data.agents[1].key, u64(0))
}

// ---- 4 to 6: when parts are read ---------------------------------------------

@(private)
seed_fake :: proc(f: ^Fake) -> bool {
	return(
		added(&f.topics, Topic_In{id = "topic:side", title = "Side", life = .Active}) &&
		added(&f.board, Task_In{id = 3, topic = "topic:side", title = "Write", kind = .Task, status = .Todo}) &&
		added(&f.agents, Agent_In{id = "agent-1", topic = "topic:side", state = .Running, agent = .Codex}) \
	)
}

@(private = "file")
expect_kept_rows :: proc(t: ^testing.T, data: ^Data, agent_id, problem: string) {
	if !testing.expect(t, data != nil) {return}
	testing.expect_value(t, data.known, bit_set[Part]{.Topics, .Board, .Agents})
	message := ""
	if problem != "" {message = fmt.tprintf("Agent tasks: %s", problem)}
	testing.expect_value(t, data.problems[.Agents], message)
	if testing.expect_value(t, len(data.topics), 1) {
		testing.expect_value(t, data.topics[0].title, "Side")
	}
	if testing.expect_value(t, len(data.tasks), 1) {
		testing.expect_value(t, data.tasks[0].title, "Write")
	}
	if testing.expect_value(t, len(data.agents), 1) {
		testing.expect_value(t, data.agents[0].id, agent_id)
	}
}

@(test)
parts_read_on_change :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, seed_fake(&f)) {return}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Published)
	testing.expect_value(t, f.calls, [Part]int{.Topics = 1, .Board = 1, .Agents = 1})
	for _ in 0 ..< 10 {
		testing.expect_value(t, read(r).status, appmodel.Read_Status.Unchanged)
	}
	testing.expect_value(t, f.calls, [Part]int{.Topics = 1, .Board = 1, .Agents = 1})
	touch(&f, .Board)
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Published)
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Unchanged)
	testing.expect_value(t, f.calls, [Part]int{.Topics = 1, .Board = 2, .Agents = 1})
	full := read(r, full = true)
	if !testing.expect_value(t, full.status, appmodel.Read_Status.Published) {return}
	testing.expect_value(t, f.calls, [Part]int{.Topics = 2, .Board = 3, .Agents = 2})
	agent_id := "agent-1"
	expect_kept_rows(t, full.data, agent_id, "")

	Attempt :: struct {
		result: Part_Result,
		status: appmodel.Read_Status,
		busy: int,
		message: string,
		stop_before: bool,
	}
	damaged :: "the data is damaged."
	unreadable :: "the data cannot be read."
	busy :: "in use by another program."
	threshold := []Attempt {
		{.Busy, .Unchanged, 1, "", false},
		{.Busy, .Unchanged, 2, "", false},
		{.Failed, .Published, 0, damaged, false},
		{.Busy, .Unchanged, 1, damaged, false},
		{.Busy, .Unchanged, 2, damaged, true},
		{.Busy, .Published, 3, busy, false},
		{.Busy, .Unchanged, 3, busy, false},
		{.Read, .Published, 0, "", false},
	}
	failures := []Attempt {
		{.Busy, .Unchanged, 1, "", false},
		{.Failed, .Published, 0, damaged, false},
		{.Busy, .Unchanged, 1, damaged, false},
		{.Failed, .Unchanged, 0, damaged, false},
		{.Busy, .Unchanged, 1, damaged, false},
		{.Busy, .Unchanged, 2, damaged, false},
		{.Failed, .Published, 0, unreadable, false},
		{.Busy, .Unchanged, 1, unreadable, false},
		{.Read, .Published, 0, "", false},
	}
	k := &r.parts[.Agents]
	calls := f.calls
	sequences := [2][]Attempt{threshold, failures}
	for attempts, phase in sequences {
		live, stamp := k.live, k.stamp
		touch(&f, .Agents)
		for attempt, i in attempts {
			if attempt.stop_before {
				stop: appservice.Signal
				appservice.signal_stop(&stop)
				draft := appmodel.Draft{allocator = context.temp_allocator}
				problem: appmodel.Problem
				testing.expect_value(t, reader_read(r, false, &stop, &draft, &problem), appmodel.Read_Status.Unchanged)
				testing.expect_value(t, f.calls, calls)
				testing.expect_value(t, k.busy, 1)
				testing.expect(t, k.again)
				testing.expect_value(t, appmodel.problem_text(&k.problem), damaged)
			}
			f.results[.Agents] = attempt.result
			if attempt.result == .Failed {f.why = attempt.message}
			if attempt.result == .Read {
				touch(&f, .Agents)
				agent_id = "agent-2" if phase == 0 else "agent-3"
				f.agents[0].id = agent_id
			}
			got := read(r)
			// Restore the last good stamp so the unsuccessful retries rely on again.
			if i == 0 {f.stamps[.Agents] = stamp}
			calls[.Agents] += 1
			testing.expect_value(t, f.calls, calls)
			testing.expect_value(t, got.status, attempt.status)
			testing.expect_value(t, k.busy, attempt.busy)
			testing.expect_value(t, k.again, attempt.result != .Read)
			testing.expect_value(t, appmodel.problem_text(&k.problem), attempt.message)
			if attempt.result == .Read {
				testing.expect_value(t, k.live, 1 - live)
				testing.expect_value(t, k.stamp, f.stamps[.Agents])
			} else {
				testing.expect_value(t, k.live, live)
				testing.expect_value(t, k.stamp, stamp)
			}
			if got.status == .Published && attempt.status == .Published {
				expect_kept_rows(t, got.data, agent_id, attempt.message)
			}
		}
		testing.expect_value(t, read(r).status, appmodel.Read_Status.Unchanged)
		testing.expect_value(t, f.calls, calls)
	}
}

@(test)
topics_settle :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, seed_fake(&f)) {return}
	f.stamps[.Topics] = {present = true, size = 1} // A
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	first := read(r)
	if !testing.expect_value(t, first.status, appmodel.Read_Status.Published) {return}
	if !testing.expect(t, first.data != nil) {return}
	testing.expect_value(t, f.calls[.Topics], 1)
	f.stamps[.Topics].size = 2 // B
	read(r)
	testing.expect_value(t, f.calls[.Topics], 1)
	f.stamps[.Topics].size = 3 // C
	read(r)
	testing.expect_value(t, f.calls[.Topics], 1)
	read(r) // C again
	testing.expect_value(t, f.calls[.Topics], 2)
	code := reader_act(r, {verb = VERB_PAUSE, key = key_of("topic:side")})
	testing.expect_value(t, code, u8(Act_Code.Done))
	testing.expect_value(t, f.pauses, 1)
	testing.expect_value(t, f.paused, "topic:side")
	testing.expect_value(t, f.pause_to, true)
	read(r)
	testing.expect_value(t, f.calls[.Topics], 3)
}

@(test)
lost_agent :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, added(&f.agents, Agent_In{id = "agent-1", topic = "topic:side", state = .Running}, Agent_In{id = "agent-2", topic = "topic:side", state = .Queued})) {return}
	f.lost_id = "agent-1"
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	got := read(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	if !testing.expect(t, got.data != nil) {return}
	if !testing.expect_value(t, len(got.data.agents), 2) {return}
	if !testing.expect_value(t, len(got.data.topics), 1) {return}
	testing.expect(t, got.data.agents[0].lost)
	if !testing.expect_value(t, len(got.data.working), 1) {return}
	testing.expect_value(t, got.data.working[0], i32(1))
	testing.expect(t, !can_cancel(&got.data.agents[0]))
	testing.expect_value(t, line_text(got.data.topics[0].lines, headers = false), "HWorking;A1;HFinished;A0;")
	testing.expect_value(t, f.owner_calls, 1) // a queued task has no owner
	for _ in 0 ..< 3 {read(r)}
	testing.expect_value(t, f.owner_calls, 1)
	touch(&f, .Agents)
	read(r)
	testing.expect_value(t, f.owner_calls, 2)
}

// ---- 7 to 10: joining, failures and limits -----------------------------------

@(test)
union_of_topics :: proc(t: ^testing.T) {
	stored := []Topic_In{{id = "topic:b"}, {id = "topic:a"}}
	tasks := []Task_In {
		{id = 1, topic = "topic:c", title = "x", kind = .Task, status = .Todo},
		{id = 2, topic = "topic:a", title = "y", kind = .Task, status = .Todo},
	}
	agents := []Agent_In{{id = "1", topic = "topic:d"}, {id = "2", topic = "topic:c"}, {id = "3", topic = "nonsense"}}
	data: Data
	if !testing.expect(t, assemble(&data, stored, tasks, agents, false, context.temp_allocator, context.temp_allocator)) {return}
	testing.expect_value(t, data.total_topics, 4)
	if !testing.expect_value(t, len(data.topics), 4) {return}
	if !testing.expect_value(t, len(data.agents), 3) {return}
	names := [4]string{"topic:b", "topic:a", "topic:c", "topic:d"}
	listed := [4]bool{true, true, false, false}
	for row, i in data.topics {
		testing.expect_value(t, row.id, names[i])
		testing.expect_value(t, row.listed, listed[i])
	}
	testing.expect_value(t, data.topics[2].title, "c")
	testing.expect_value(t, data.agents[2].topic, i32(-1))
}

@(test)
partial_failure :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, seed_fake(&f)) {return}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	// The failed refresh below needs rows that were read before it.
	first := read(r)
	if !testing.expect_value(t, first.status, appmodel.Read_Status.Published) {return}
	if !testing.expect(t, first.data != nil) {return}
	if !testing.expect_value(t, len(first.data.tasks), 1) {return}
	f.results[.Board], f.why = .Failed, "the data is damaged."
	touch(&f, .Board)
	got := read(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	if !testing.expect(t, got.data != nil) {return}
	// A part that was read once stays known while its refresh fails.
	testing.expect_value(t, got.data.known, bit_set[Part]{.Topics, .Board, .Agents})
	testing.expect_value(t, len(got.data.topics), 1)
	testing.expect_value(t, len(got.data.agents), 1)
	testing.expect_value(t, len(got.data.tasks), 1)
	testing.expect_value(t, got.data.problems[.Board], "Task board: the data is damaged.")
	testing.expect_value(t, got.data.problems[.Topics], "")
	before := f.calls[.Board]
	read(r)
	testing.expect_value(t, f.calls[.Board], before + 1)
	f.results[.Board] = .Read
	cleared := read(r)
	testing.expect_value(t, cleared.status, appmodel.Read_Status.Published)
	if !testing.expect(t, cleared.data != nil) {return}
	testing.expect_value(t, cleared.data.problems[.Board], "")
}

@(test)
busy_is_quiet :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, seed_fake(&f)) {return}
	f.results[.Agents] = .Busy
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	first := read(r)
	if !testing.expect(t, first.data != nil) {return}
	testing.expect_value(t, first.data.known, bit_set[Part]{.Topics, .Board})
	testing.expect_value(t, first.data.problems[.Agents], "")
	testing.expect(t, first.data.loading)
	read(r)
	testing.expect_value(t, r.parts[.Agents].problem.n, 0)
	third := read(r)
	if !testing.expect(t, third.data != nil) {return}
	testing.expect_value(t, third.data.problems[.Agents], "Agent tasks: in use by another program.")
	f.results[.Agents] = .Read
	good := read(r)
	if !testing.expect(t, good.data != nil) {return}
	testing.expect_value(t, good.data.problems[.Agents], "")
	testing.expect(t, !good.data.loading)
}

@(test)
limits :: proc(t: ^testing.T) {
	stored := make([]Topic_In, 300, context.temp_allocator)
	for &s, i in stored {s.id = fmt.tprintf("topic:t%d", i)}
	long := strings.concatenate({strings.repeat("a", 239, context.temp_allocator), "é"}, context.temp_allocator)
	tasks := []Task_In {
		{id = 1, topic = "topic:t299", title = "dropped", kind = .Task, status = .Todo},
		{id = 2, topic = "topic:t0", title = long, kind = .Task, status = .Done},
	}
	data: Data
	if !testing.expect(t, assemble(&data, stored, tasks, nil, false, context.temp_allocator, context.temp_allocator)) {return}
	if !testing.expect_value(t, len(data.tasks), 2) {return}
	testing.expect_value(t, len(data.topics), 256)
	testing.expect_value(t, data.total_topics, 300)
	testing.expect_value(t, data.tasks[0].topic, i32(-1))
	testing.expect_value(t, data.open, 1)
	testing.expect_value(t, len(data.tasks[1].title), 239)
}

// ---- 11: actions -------------------------------------------------------------

@(test)
act_resolves :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, added(&f.agents, Agent_In{id = "agent-new", topic = "topic:side", state = .Running}, Agent_In{id = "agent-old", topic = "topic:side", state = .Running})) {return}
	f.cancel_code = .Requested
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	got := read(r)
	if !testing.expect_value(t, got.status, appmodel.Read_Status.Published) {return}
	if !testing.expect(t, got.data != nil) {return}
	if !testing.expect_value(t, len(got.data.agents), 2) {return}
	testing.expect_value(t, reader_act(r, {verb = VERB_CANCEL, key = key_of("agent-old")}), u8(Act_Code.Requested))
	testing.expect_value(t, f.cancels, 1)
	testing.expect_value(t, f.cancelled, "agent-old")
	testing.expect_value(t, reader_act(r, {verb = VERB_CANCEL, key = key_of("zzz")}), u8(Act_Code.Gone))
	testing.expect_value(t, reader_act(r, {verb = VERB_CANCEL, key = 0}), u8(Act_Code.Gone))
	testing.expect_value(t, f.cancels, 1)
	testing.expect_value(t, f.cancelled, "agent-old")
	if !testing.expect_value(t, len(f.agents), 2) {return}
	pop(&f.agents)
	touch(&f, .Agents)
	fresh := read(r)
	if !testing.expect_value(t, fresh.status, appmodel.Read_Status.Published) {return}
	if !testing.expect(t, fresh.data != nil) {return}
	if !testing.expect_value(t, len(fresh.data.agents), 1) {return}
	testing.expect_value(t, reader_act(r, {verb = VERB_CANCEL, key = key_of("agent-old")}), u8(Act_Code.Gone))
	testing.expect_value(t, f.cancels, 1)
	testing.expect_value(t, reader_act(r, {verb = 9, key = key_of("agent-new")}), appmodel.CODE_UNSUPPORTED)
}

// ---- 12 and 13: the real stores ----------------------------------------------

// Runs with a new private folder below TMPDIR, by its canonical path, or not at
// all. The folder is removed afterwards.
@(private = "file")
with_folder :: proc(a: mem.Allocator, user: rawptr, run: proc(user: rawptr, folder: string)) -> bool {
	made, err := os.make_directory_temp("", "topics-screen-*", context.allocator)
	if err != nil {return false}
	defer delete(made)
	defer os.remove_all(made)
	spelled, serr := strings.clone_to_cstring(made, context.temp_allocator)
	if serr != nil {return false}
	buffer: [posix.PATH_MAX]u8
	real := posix.realpath(spelled, raw_data(buffer[:]))
	if real == nil {return false}
	folder, cerr := strings.clone(string(real), a)
	if cerr != nil || folder == "" {return false}
	defer delete(folder, a)
	run(user, folder)
	return true
}

@(private = "file")
make_private :: proc(path: string) -> bool {
	spelled, err := strings.clone_to_cstring(path, context.temp_allocator)
	return err == nil && posix.mkdir(spelled, {.IRUSR, .IWUSR, .IXUSR}) == .OK
}

@(private = "file")
open_folder :: proc(path: string) -> (i32, bool) {
	spelled, err := strings.clone_to_cstring(path, context.temp_allocator)
	if err != nil {return -1, false}
	fd := i32(posix.open(spelled, {.DIRECTORY, .CLOEXEC, .NOFOLLOW}))
	return fd, fd >= 0
}

// The whole file in the temporary allocator, or nothing to compare.
@(private = "file")
file_bytes :: proc(path: string) -> (string, bool) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) == 0 {return "", false}
	return string(data), true
}

// The lifecycle of the second topic, only from a list that succeeded with both:
// views keeps what an earlier list wrote.
@(private = "file")
second_life :: proc(views: ^[tp.MAX_TOPICS]tp.View, n: int, why: tp.Reason) -> (tp.Lifecycle, bool) {
	if why != .None || n != 2 {return .Active, false}
	return views[1].life, true
}

@(private = "file")
entries :: proc(path: string) -> int {
	handle, err := os.open(path)
	if err != nil {return -1}
	defer os.close(handle)
	found, rerr := os.read_dir(handle, -1, context.temp_allocator)
	if rerr != nil {return -1}
	return len(found)
}

@(private = "file")
record :: proc(id: string, started: i64) -> delegatestore.Record {
	r := delegatestore.Record {
		id          = id,
		topic       = "topic:side",
		working_dir = "/work",
		model       = "m",
		agent       = .Codex,
		started_ms  = started,
		deadline_ms = 1000,
	}
	r.access = {.Read_Only, .Stated}
	return r
}

// Setup that fails is reported and nothing is built on it.
@(test)
refused_folder_runs_nothing :: proc(t: ^testing.T) {
	calls := 0
	count :: proc(user: rawptr, folder: string) {
		(^int)(user)^ += 1
		// Later steps of the setup refuse as well.
		_, opened := open_folder(fmt.tprintf("%s/absent", folder))
		if opened {(^int)(user)^ += 100}
		_, read_whole := file_bytes(fmt.tprintf("%s/absent", folder))
		if read_whole {(^int)(user)^ += 100}
		if make_private(folder) {(^int)(user)^ += 100}
	}
	none := Failing{backing = context.allocator}
	testing.expect(t, !with_folder({procedure = failing_proc, data = &none}, &calls, count))
	testing.expect(t, none.failed)
	testing.expect_value(t, calls, 0)
	testing.expect(t, with_folder(context.allocator, &calls, count))
	testing.expect_value(t, calls, 1)

	// A second list that failed or came short gives nothing, whatever an earlier
	// one left in the views.
	views, err := new([tp.MAX_TOPICS]tp.View, context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer free(views)
	views[1].life = .Paused
	_, short := second_life(views, 1, .None)
	_, failed := second_life(views, 2, .IO)
	life, whole := second_life(views, 2, .None)
	testing.expect(t, !short && !failed)
	testing.expect(t, whole && life == .Paused)
}

@(test)
native_store :: proc(t: ^testing.T) {
	testing.expect(t, with_folder(context.allocator, t, native_store_case), "no private folder")
}

@(private = "file")
native_store_case :: proc(user: rawptr, home: string) {
	t := (^testing.T)(user)
	{
		r, ok := reader_open(production_store(), home, context.allocator)
		if !testing.expect(t, ok) {return}
		defer reader_close(r)
		got := read(r)
		testing.expect_value(t, got.status, appmodel.Read_Status.Published)
		if !testing.expect(t, got.data != nil) {return}
		testing.expect_value(t, len(got.data.topics), 0)
		testing.expect_value(t, len(got.data.tasks), 0)
		testing.expect_value(t, len(got.data.agents), 0)
		for problem in got.data.problems {testing.expect_value(t, problem, "")}
		testing.expect_value(t, entries(home), 0)
	}
	noko := fmt.tprintf("%s/.noko", home)
	app := fmt.tprintf("%s/nokoapp", noko)
	topics_dir := fmt.tprintf("%s/topics", app)
	drones_dir := fmt.tprintf("%s/drones", app)
	for folder in ([]string{noko, app, topics_dir, drones_dir}) {
		if !testing.expect(t, make_private(folder), folder) {return}
	}

	topics_fd, topics_open := open_folder(topics_dir)
	if !testing.expect(t, topics_open) {return}
	defer posix.close(posix.FD(topics_fd))
	side, made := wb.topic_make("topic:side")
	if !testing.expect(t, made) {return}
	created := ts.apply_default(topics_fd, tp.MainBot_ID(1), side, tp.Create{title = "Side", repository = {kind = .Local}}, context.temp_allocator)
	if !testing.expect_value(t, created.reason, tp.Reason.None) {return}

	drones_fd, drones_open := open_folder(drones_dir)
	if !testing.expect(t, drones_open) {return}
	defer posix.close(posix.FD(drones_fd))
	s, status := delegatestore.open(drones_fd, drones_dir, .Create)
	if !testing.expect_value(t, status, delegatestore.Status.Ok) {return}
	defer delegatestore.close(&s)
	for id, i in ([]string{"drone-1", "drone-2"}) {
		_, inserted := delegatestore.insert(&s, record(id, i64(1000 + i)), {}, .Running)
		if !testing.expect_value(t, inserted, delegatestore.Status.Ok) {return}
	}
	// The newer one has a live owner; the older one has none.
	buffer: [64]u8
	name, named := delegatestore.run_lock_name(&buffer, "drone-2")
	if !testing.expect(t, named) {return}
	lock: delegatestore.Lock
	if !testing.expect_value(t, delegatestore.lock_acquire(&lock, drones_fd, name, false), delegatestore.Lock_State.Free) {return}
	defer delegatestore.lock_release(&lock)

	image := fmt.tprintf("%s/topics.img", topics_dir)
	database := fmt.tprintf("%s/drones.db", drones_dir)
	image_read, image_whole := file_bytes(image)
	database_read, database_whole := file_bytes(database)
	if !testing.expect(t, image_whole && database_whole) {return}
	image_before, ierr := strings.clone(image_read, context.allocator)
	defer delete(image_before)
	database_before, derr := strings.clone(database_read, context.allocator)
	defer delete(database_before)
	if !testing.expect(t, ierr == nil && derr == nil) {return}

	r, ok := reader_open(production_store(), home, context.allocator)
	if !testing.expect(t, ok) {return}
	defer reader_close(r)
	got := read(r)
	if !testing.expect(t, got.data != nil) {return}
	testing.expect_value(t, len(got.data.topics), 2) // General and side
	if !testing.expect_value(t, len(got.data.agents), 2) {return}
	testing.expect_value(t, got.data.agents[0].id, "drone-2")
	testing.expect(t, !got.data.agents[0].lost)
	testing.expect(t, got.data.agents[1].lost)
	testing.expect_value(t, len(got.data.working), 1)
	image_after, image_again := file_bytes(image)
	database_after, database_again := file_bytes(database)
	if !testing.expect(t, image_again && database_again) {return}
	testing.expect(t, image_after == image_before)
	testing.expect(t, database_after == database_before)

	testing.expect_value(t, reader_act(r, {verb = VERB_CANCEL, key = key_of("drone-2")}), u8(Act_Code.Requested))
	asked, found := delegatestore.get(&s, "drone-2")
	if !testing.expect_value(t, found, delegatestore.Status.Ok) {return}
	testing.expect(t, asked.cancel_requested)
	testing.expect_value(t, reader_act(r, {verb = VERB_PAUSE, key = key_of("topic:side")}), u8(Act_Code.Done))
	views, verr := new([tp.MAX_TOPICS]tp.View, context.allocator)
	if !testing.expect(t, verr == nil) {return}
	defer free(views)
	n, why := ts.list(topics_fd, tp.MainBot_ID(1), views, context.temp_allocator)
	paused, listed := second_life(views, n, why)
	if !testing.expect(t, listed) {return}
	testing.expect_value(t, paused, tp.Lifecycle.Paused)
	testing.expect_value(t, reader_act(r, {verb = VERB_RESUME, key = key_of("topic:side")}), u8(Act_Code.Done))
	n, why = ts.list(topics_fd, tp.MainBot_ID(1), views, context.temp_allocator)
	active, relisted := second_life(views, n, why)
	if !testing.expect(t, relisted) {return}
	testing.expect_value(t, active, tp.Lifecycle.Active)

	topics_spelled, serr := strings.clone_to_cstring(topics_dir, context.temp_allocator)
	if !testing.expect(t, serr == nil) {return}
	testing.expect(t, posix.chmod(topics_spelled, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH}) == .OK)
	refused := read(r, full = true)
	if !testing.expect(t, refused.data != nil) {return}
	testing.expect_value(t, refused.data.problems[.Topics], "Topics: the folder or file is not private to you.")
	testing.expect_value(t, len(refused.data.agents), 2)

	history_page_keeps_exact_event_receipt_and_run(t)
}

@(test)
recent_limit :: proc(t: ^testing.T) {
	testing.expect(t, with_folder(context.allocator, t, recent_case), "no private folder")
}

@(private = "file")
recent_case :: proc(user: rawptr, dir: string) {
	t := (^testing.T)(user)
	fd, opened := open_folder(dir)
	if !testing.expect(t, opened) {return}
	defer posix.close(posix.FD(fd))
	s, status := delegatestore.open(fd, dir, .Create)
	if !testing.expect_value(t, status, delegatestore.Status.Ok) {return}
	defer delegatestore.close(&s)
	for i in 1 ..= 5 {
		_, inserted := delegatestore.insert(&s, record(fmt.tprintf("id-%d", i), 1000), {}, .Queued)
		if !testing.expect_value(t, inserted, delegatestore.Status.Ok) {return}
	}
	three, more, got := delegatestore.recent(&s, 3)
	if !testing.expect_value(t, got, delegatestore.Status.Ok) {return}
	testing.expect(t, more)
	if !testing.expect_value(t, len(three), 3) {return}
	testing.expect_value(t, three[0].id, "id-5")
	testing.expect_value(t, three[2].id, "id-3")
	all, older, all_got := delegatestore.recent(&s, 5)
	if !testing.expect_value(t, all_got, delegatestore.Status.Ok) {return}
	testing.expect_value(t, len(all), 5)
	testing.expect(t, !older)
	none, any_older, none_got := delegatestore.recent(&s, 0)
	if !testing.expect_value(t, none_got, delegatestore.Status.Ok) {return}
	testing.expect_value(t, len(none), 0)
	testing.expect(t, !any_older)
}

// The releases of one call, by the folder each number named, and the one that is
// refused. Every release is made for real.
@(private = "file")
Releases :: struct {
	seen:       [8]u64, // inodes, in order
	count:      int,
	refuse:     int, // from 1; 0 none
	refuse_all: bool,
	failures:   int, // releases that did not happen
}

@(private = "file")
release_folder :: proc(user: rawptr, fd: i32) -> bool {
	r := (^Releases)(user)
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) == .OK && r.count < len(r.seen) {r.seen[r.count] = u64(st.st_ino)}
	r.count += 1
	if posix.close(posix.FD(fd)) != .OK {r.failures += 1}
	return !r.refuse_all && r.count != r.refuse
}

@(private = "file")
inode_of :: proc(path: string) -> u64 {
	spelled, err := strings.clone_to_cstring(path, context.temp_allocator)
	st: posix.stat_t
	if err != nil || posix.stat(spelled, &st) != .OK {return 0}
	return u64(st.st_ino)
}

@(test)
folder_releases :: proc(t: ^testing.T) {
	testing.expect(t, with_folder(context.allocator, t, folder_releases_case), "no private folder")
}

@(private = "file")
folder_releases_case :: proc(user: rawptr, home: string) {
	t := (^testing.T)(user)
	noko := fmt.tprintf("%s/.noko", home)
	app := fmt.tprintf("%s/nokoapp", noko)
	topics_dir := fmt.tprintf("%s/topics", app)
	drones_dir := fmt.tprintf("%s/drones", app)
	for folder in ([]string{noko, app}) {
		if !testing.expect(t, make_private(folder), folder) {return}
	}
	releases: Releases
	folders := Folders{user = &releases, close = release_folder}
	store := production_store()
	store.user = &folders
	a := context.temp_allocator
	why: appmodel.Problem

	// An absent part behind a root that was not released is a failure.
	{
		releases = {refuse = 1}
		out: []Topic_In
		testing.expect_value(t, store.topics(store.user, home, a, &out, &why), Part_Result.Failed)
		testing.expect_value(t, appmodel.problem_text(&why), "a folder could not be closed.")
		testing.expect_value(t, releases.count, 1)
		testing.expect_value(t, releases.seen[0], inode_of(app))
	}
	for folder in ([]string{topics_dir, drones_dir}) {
		if !testing.expect(t, make_private(folder), folder) {return}
	}
	topics_fd, topics_open := open_folder(topics_dir)
	if !testing.expect(t, topics_open) {return}
	defer posix.close(posix.FD(topics_fd))
	side, made := wb.topic_make("topic:side")
	if !testing.expect(t, made) {return}
	created := ts.apply_default(topics_fd, tp.MainBot_ID(1), side, tp.Create{title = "Side", repository = {kind = .Local}}, a)
	if !testing.expect_value(t, created.reason, tp.Reason.None) {return}
	drones_fd, drones_open := open_folder(drones_dir)
	if !testing.expect(t, drones_open) {return}
	defer posix.close(posix.FD(drones_fd))
	s, status := delegatestore.open(drones_fd, drones_dir, .Create)
	if !testing.expect_value(t, status, delegatestore.Status.Ok) {return}
	defer delegatestore.close(&s)
	for id, i in ([]string{"drone-1", "drone-2"}) {
		_, inserted := delegatestore.insert(&s, record(id, i64(1000 + i)), {}, .Running)
		if !testing.expect_value(t, inserted, delegatestore.Status.Ok) {return}
	}
	buffer: [64]u8
	name, named := delegatestore.run_lock_name(&buffer, "drone-2")
	if !testing.expect(t, named) {return}
	lock: delegatestore.Lock
	if !testing.expect_value(t, delegatestore.lock_acquire(&lock, drones_fd, name, false), delegatestore.Lock_State.Free) {return}
	defer delegatestore.lock_release(&lock)

	// Each call releases the root, then its own folder, once.
	released :: proc(t: ^testing.T, r: ^Releases, root, part: u64, loc := #caller_location) {
		testing.expect_value(t, r.count, 2, loc = loc)
		testing.expect_value(t, r.seen[0], root, loc = loc)
		testing.expect_value(t, r.seen[1], part, loc = loc)
		testing.expect_value(t, r.failures, 0, loc = loc)
	}
	root_ino, topics_ino, drones_ino := inode_of(app), inode_of(topics_dir), inode_of(drones_dir)
	for refuse in 0 ..= 2 {
		out: []Topic_In
		releases = {refuse = refuse}
		want := Part_Result.Read if refuse == 0 else .Failed
		testing.expect_value(t, store.topics(store.user, home, a, &out, &why), want)
		released(t, &releases, root_ino, topics_ino)
		agents: []Agent_In
		more: bool
		releases = {refuse = refuse}
		testing.expect_value(t, store.agents(store.user, home, a, &agents, &more, &why), want)
		released(t, &releases, root_ino, drones_ino)
		// drone-1 has no owner, but only a probe that released everything says so.
		releases = {refuse = refuse}
		testing.expect_value(t, store.owner(store.user, home, "drone-1"), Owner.Lost if refuse == 0 else .Alive)
		released(t, &releases, root_ino, drones_ino)
	}

	// Not applied behind a refused root release; applied once and told apart
	// behind a refused release of the folder.
	releases = {refuse = 1}
	testing.expect_value(t, store.cancel(store.user, home, "drone-2"), Act_Code.Failed)
	released(t, &releases, root_ino, drones_ino)
	before, found := delegatestore.get(&s, "drone-2")
	testing.expect(t, found == .Ok && !before.cancel_requested)
	releases = {refuse = 2}
	testing.expect_value(t, store.cancel(store.user, home, "drone-2"), Act_Code.Requested_Unclosed)
	released(t, &releases, root_ino, drones_ino)
	after, again := delegatestore.get(&s, "drone-2")
	testing.expect(t, again == .Ok && after.cancel_requested)

	views, verr := new([tp.MAX_TOPICS]tp.View, context.allocator)
	if !testing.expect(t, verr == nil) {return}
	defer free(views)
	releases = {refuse = 1}
	testing.expect_value(t, store.pause(store.user, home, "topic:side", true), Act_Code.Failed)
	released(t, &releases, root_ino, topics_ino)
	n, listed_why := ts.list(topics_fd, tp.MainBot_ID(1), views, a)
	life, listed := second_life(views, n, listed_why)
	testing.expect(t, listed && life == .Active)
	releases = {refuse = 2}
	testing.expect_value(t, store.pause(store.user, home, "topic:side", true), Act_Code.Done_Unclosed)
	released(t, &releases, root_ino, topics_ino)
	n, listed_why = ts.list(topics_fd, tp.MainBot_ID(1), views, a)
	life, listed = second_life(views, n, listed_why)
	testing.expect(t, listed && life == .Paused)

	// The reader keeps its rows over refused releases and recovers.
	releases = {}
	r, ok := reader_open(store, home, context.allocator)
	if !testing.expect(t, ok) {return}
	defer reader_close(r)
	clean := read(r)
	if !testing.expect(t, clean.data != nil) {return}
	testing.expect_value(t, len(clean.data.topics), 2)
	testing.expect_value(t, len(clean.data.agents), 2)
	releases = {refuse_all = true}
	refused := read(r, full = true)
	if !testing.expect(t, refused.data != nil) {return}
	testing.expect_value(t, len(refused.data.topics), 2)
	testing.expect_value(t, len(refused.data.agents), 2)
	testing.expect_value(t, refused.data.problems[.Topics], "Topics: a folder could not be closed.")
	testing.expect_value(t, refused.data.problems[.Agents], "Agent tasks: a folder could not be closed.")
	releases = {}
	recovered := read(r)
	if !testing.expect(t, recovered.data != nil) {return}
	testing.expect_value(t, recovered.data.problems[.Topics], "")
	testing.expect_value(t, recovered.data.problems[.Agents], "")
}
