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

@(private)
opened :: proc(t: ^testing.T, f: ^Fake) -> ^Reader {
	r, ok := reader_open(store_of(f), "/home", context.allocator)
	testing.expect(t, ok)
	return r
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
			append(&agents, Agent_In{id = fmt.aprintf("agent-%d", i, allocator = a), topic = names[s.topic], state = s.state, lost = s.lost})
		} else {
			index[i] = len(tasks)
			append(&tasks, Task_In{id = u64(i + 1), topic = names[s.topic], title = "t", kind = .Task, status = s.status})
		}
	}
	data: Data
	testing.expect(t, assemble(&data, stored[:topic_count], tasks[:], agents[:], false, a, a))
	testing.expect_value(t, len(data.topics), topic_count)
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
	testing.expect(t, assemble(&data, stored, tasks, agents, false, context.temp_allocator, context.temp_allocator))
	testing.expect_value(t, len(data.topics), 1)
	// The anchor is left out, so the folder is task 0.
	testing.expect_value(t, len(data.tasks), 4)
	testing.expect_value(
		t,
		line_text(data.topics[0].lines),
		"HWorking=2;A0;A1;HTodo=2;T0;T1;HIn_Progress=1;T3;HDone=1;T2;HFinished=1;A2;",
	)
	testing.expect_value(t, data.open, 1)
	testing.expect_value(t, data.topics[0].open, 1)
	testing.expect_value(t, data.topics[0].working, 2)
	testing.expect_value(t, len(data.working), 2)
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
	testing.expect(t, assemble(&data, nil, nil, agents, false, context.temp_allocator, context.temp_allocator))
	testing.expect(t, data.agents[0].key != 0)
	testing.expect_value(t, data.agents[1].key, u64(0))
}

// ---- 4 to 6: when parts are read ---------------------------------------------

@(private = "file")
seed_fake :: proc(f: ^Fake) {
	append(&f.topics, Topic_In{id = "topic:side", title = "Side", life = .Active})
	append(&f.board, Task_In{id = 3, topic = "topic:side", title = "Write", kind = .Task, status = .Todo})
	append(&f.agents, Agent_In{id = "agent-1", topic = "topic:side", state = .Running, agent = .Codex})
}

@(test)
parts_read_on_change :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	seed_fake(&f)
	r := opened(t, &f)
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
	testing.expect_value(t, read(r, full = true).status, appmodel.Read_Status.Published)
	testing.expect_value(t, f.calls, [Part]int{.Topics = 2, .Board = 3, .Agents = 2})
}

@(test)
topics_settle :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	seed_fake(&f)
	f.stamps[.Topics] = {present = true, size = 1} // A
	r := opened(t, &f)
	defer reader_close(r)
	read(r)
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
	append(&f.agents, Agent_In{id = "agent-1", topic = "topic:side", state = .Running})
	append(&f.agents, Agent_In{id = "agent-2", topic = "topic:side", state = .Queued})
	f.lost_id = "agent-1"
	r := opened(t, &f)
	defer reader_close(r)
	got := read(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	if got.data == nil {testing.fail_now(t, "nothing published")}
	testing.expect(t, got.data.agents[0].lost)
	testing.expect_value(t, len(got.data.working), 1)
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
	testing.expect(t, assemble(&data, stored, tasks, agents, false, context.temp_allocator, context.temp_allocator))
	testing.expect_value(t, data.total_topics, 4)
	if len(data.topics) != 4 {testing.fail_now(t, "not four rows")}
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
	seed_fake(&f)
	r := opened(t, &f)
	defer reader_close(r)
	read(r)
	f.results[.Board], f.why = .Failed, "the data is damaged."
	touch(&f, .Board)
	got := read(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	if got.data == nil {testing.fail_now(t, "nothing published")}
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
	if cleared.data == nil {testing.fail_now(t, "nothing published")}
	testing.expect_value(t, cleared.data.problems[.Board], "")
}

@(test)
busy_is_quiet :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	seed_fake(&f)
	f.results[.Agents] = .Busy
	r := opened(t, &f)
	defer reader_close(r)
	first := read(r)
	if first.data == nil {testing.fail_now(t, "nothing published")}
	testing.expect_value(t, first.data.problems[.Agents], "")
	testing.expect(t, first.data.loading)
	read(r)
	testing.expect_value(t, r.parts[.Agents].problem.n, 0)
	third := read(r)
	if third.data == nil {testing.fail_now(t, "nothing published")}
	testing.expect_value(t, third.data.problems[.Agents], "Agent tasks: in use by another program.")
	f.results[.Agents] = .Read
	good := read(r)
	if good.data == nil {testing.fail_now(t, "nothing published")}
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
	testing.expect(t, assemble(&data, stored, tasks, nil, false, context.temp_allocator, context.temp_allocator))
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
	append(&f.agents, Agent_In{id = "agent-new", topic = "topic:side", state = .Running})
	append(&f.agents, Agent_In{id = "agent-old", topic = "topic:side", state = .Running})
	f.cancel_code = .Requested
	r := opened(t, &f)
	defer reader_close(r)
	read(r)
	testing.expect_value(t, reader_act(r, {verb = VERB_CANCEL, key = key_of("agent-old")}), u8(Act_Code.Requested))
	testing.expect_value(t, f.cancels, 1)
	testing.expect_value(t, f.cancelled, "agent-old")
	testing.expect_value(t, reader_act(r, {verb = VERB_CANCEL, key = key_of("zzz")}), u8(Act_Code.Gone))
	testing.expect_value(t, reader_act(r, {verb = VERB_CANCEL, key = 0}), u8(Act_Code.Gone))
	testing.expect_value(t, f.cancels, 1)
	pop(&f.agents)
	touch(&f, .Agents)
	read(r)
	testing.expect_value(t, reader_act(r, {verb = VERB_CANCEL, key = key_of("agent-old")}), u8(Act_Code.Gone))
	testing.expect_value(t, f.cancels, 1)
	testing.expect_value(t, reader_act(r, {verb = 9, key = key_of("agent-new")}), appmodel.CODE_UNSUPPORTED)
}

// ---- 12 and 13: the real stores ----------------------------------------------

// A new private folder below TMPDIR, by its canonical path.
@(private = "file")
private_folder :: proc(t: ^testing.T) -> string {
	made, err := os.make_directory_temp("", "topics-screen-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(made)
	buffer: [posix.PATH_MAX]u8
	real := posix.realpath(strings.clone_to_cstring(made, context.temp_allocator), raw_data(buffer[:]))
	return strings.clone(string(real), context.allocator)
}

@(private = "file")
make_private :: proc(t: ^testing.T, path: string) {
	testing.expect(t, posix.mkdir(strings.clone_to_cstring(path, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR}) == .OK)
}

@(private = "file")
open_folder :: proc(t: ^testing.T, path: string) -> i32 {
	fd := i32(posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.DIRECTORY, .CLOEXEC, .NOFOLLOW}))
	testing.expect(t, fd >= 0)
	return fd
}

@(private = "file")
file_bytes :: proc(t: ^testing.T, path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, err == nil)
	return string(data)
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

@(test)
native_store :: proc(t: ^testing.T) {
	home := private_folder(t)
	defer delete(home)
	defer os.remove_all(home)
	{
		r, ok := reader_open(production_store(), home, context.allocator)
		testing.expect(t, ok)
		defer reader_close(r)
		got := read(r)
		testing.expect_value(t, got.status, appmodel.Read_Status.Published)
		if got.data == nil {testing.fail_now(t, "nothing published")}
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
	make_private(t, noko)
	make_private(t, app)
	make_private(t, topics_dir)
	make_private(t, drones_dir)

	topics_fd := open_folder(t, topics_dir)
	defer posix.close(posix.FD(topics_fd))
	side, made := wb.topic_make("topic:side")
	testing.expect(t, made)
	created := ts.apply_default(topics_fd, tp.MainBot_ID(1), side, tp.Create{title = "Side", repository = {kind = .Local}}, context.temp_allocator)
	testing.expect_value(t, created.reason, tp.Reason.None)

	drones_fd := open_folder(t, drones_dir)
	defer posix.close(posix.FD(drones_fd))
	s, status := delegatestore.open(drones_fd, drones_dir, .Create)
	testing.expect_value(t, status, delegatestore.Status.Ok)
	defer delegatestore.close(&s)
	for id, i in ([]string{"drone-1", "drone-2"}) {
		_, inserted := delegatestore.insert(&s, record(id, i64(1000 + i)), {}, .Running)
		testing.expect_value(t, inserted, delegatestore.Status.Ok)
	}
	// The newer one has a live owner; the older one has none.
	buffer: [64]u8
	name, named := delegatestore.run_lock_name(&buffer, "drone-2")
	testing.expect(t, named)
	lock: delegatestore.Lock
	testing.expect_value(t, delegatestore.lock_acquire(&lock, drones_fd, name, false), delegatestore.Lock_State.Free)
	defer delegatestore.lock_release(&lock)

	image := fmt.tprintf("%s/topics.img", topics_dir)
	database := fmt.tprintf("%s/drones.db", drones_dir)
	image_before := strings.clone(file_bytes(t, image), context.allocator)
	defer delete(image_before)
	database_before := strings.clone(file_bytes(t, database), context.allocator)
	defer delete(database_before)

	r, ok := reader_open(production_store(), home, context.allocator)
	testing.expect(t, ok)
	defer reader_close(r)
	got := read(r)
	if got.data == nil {testing.fail_now(t, "nothing published")}
	testing.expect_value(t, len(got.data.topics), 2) // General and side
	testing.expect_value(t, len(got.data.agents), 2)
	testing.expect_value(t, got.data.agents[0].id, "drone-2")
	testing.expect(t, !got.data.agents[0].lost)
	testing.expect(t, got.data.agents[1].lost)
	testing.expect_value(t, len(got.data.working), 1)
	testing.expect(t, file_bytes(t, image) == image_before)
	testing.expect(t, file_bytes(t, database) == database_before)

	testing.expect_value(t, reader_act(r, {verb = VERB_CANCEL, key = key_of("drone-2")}), u8(Act_Code.Requested))
	asked, found := delegatestore.get(&s, "drone-2")
	testing.expect_value(t, found, delegatestore.Status.Ok)
	testing.expect(t, asked.cancel_requested)
	testing.expect_value(t, reader_act(r, {verb = VERB_PAUSE, key = key_of("topic:side")}), u8(Act_Code.Done))
	views: ^[tp.MAX_TOPICS]tp.View = new([tp.MAX_TOPICS]tp.View, context.allocator)
	defer free(views)
	n, why := ts.list(topics_fd, tp.MainBot_ID(1), views, context.temp_allocator)
	testing.expect_value(t, why, tp.Reason.None)
	testing.expect_value(t, n, 2)
	testing.expect_value(t, views[1].life, tp.Lifecycle.Paused)
	testing.expect_value(t, reader_act(r, {verb = VERB_RESUME, key = key_of("topic:side")}), u8(Act_Code.Done))
	n, why = ts.list(topics_fd, tp.MainBot_ID(1), views, context.temp_allocator)
	testing.expect_value(t, views[1].life, tp.Lifecycle.Active)

	testing.expect(t, posix.chmod(strings.clone_to_cstring(topics_dir, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH}) == .OK)
	refused := read(r, full = true)
	if refused.data == nil {testing.fail_now(t, "nothing published")}
	testing.expect_value(t, refused.data.problems[.Topics], "Topics: the folder or file is not private to you.")
	testing.expect_value(t, len(refused.data.agents), 2)
}

@(test)
recent_limit :: proc(t: ^testing.T) {
	dir := private_folder(t)
	defer delete(dir)
	defer os.remove_all(dir)
	fd := open_folder(t, dir)
	defer posix.close(posix.FD(fd))
	s, status := delegatestore.open(fd, dir, .Create)
	testing.expect_value(t, status, delegatestore.Status.Ok)
	defer delegatestore.close(&s)
	for i in 1 ..= 5 {
		_, inserted := delegatestore.insert(&s, record(fmt.tprintf("id-%d", i), 1000), {}, .Queued)
		testing.expect_value(t, inserted, delegatestore.Status.Ok)
	}
	three, more, got := delegatestore.recent(&s, 3)
	testing.expect_value(t, got, delegatestore.Status.Ok)
	testing.expect(t, more)
	testing.expect_value(t, len(three), 3)
	if len(three) == 3 {
		testing.expect_value(t, three[0].id, "id-5")
		testing.expect_value(t, three[2].id, "id-3")
	}
	all, older, _ := delegatestore.recent(&s, 5)
	testing.expect_value(t, len(all), 5)
	testing.expect(t, !older)
	none, any_older, _ := delegatestore.recent(&s, 0)
	testing.expect_value(t, len(none), 0)
	testing.expect(t, !any_older)
}
