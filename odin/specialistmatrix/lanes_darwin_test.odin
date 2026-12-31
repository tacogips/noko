#+test
#+build darwin
// The intake lane against a real store and a poll that the test answers. Run
// below a private TMPDIR: the store refuses a folder that others can write.
package specialist_matrix

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import mx "../connectors/matrix"
import "../connectors/transport"
import host "../specialisthost"
import "../specialisthost/testfds"

@(private = "file")
Rival :: struct {
	// lifetime: the fixture owns the store, the temporary allocator the key and
	// the positions asked from. discard clears rival before either ends.
	store:     ^host.Store,
	key:       string,
	moves:     int, // polls during which the rival still moves the position
	asked:     [4]string,
	polls:     int,
	refuse_at: int, // temporary allocation of the next poll to refuse, from one
	calls:     int, // temporary allocations of the last poll
	stale:     bool, // the rival's write expects a position that is not stored
	failed:    bool, // the poll gave up without a page
}

@(private = "file", thread_local)
rival: Rival

// Refuses the clone of one directory callback and counts the opens.
@(private = "file")
Paths :: struct {
	refuse_at, callbacks, opens: int,
}

@(private = "file", thread_local)
paths: Paths

@(private = "file")
open_directory :: proc(path: string) -> i32 {
	paths.callbacks += 1
	refusing := Refusing{backing = context.temp_allocator, fail_at = paths.callbacks == paths.refuse_at ? 1 : 0}
	name, failed := strings.clone_to_cstring(path, {refusing_proc, &refusing})
	if failed != nil {return -1}
	paths.opens += 1
	return i32(posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
}

// The page that advances from since. While moves is left, another connection
// commits its own position before the answer arrives. Everything that can fail
// comes before that write, and a move counts only once it is committed.
@(private = "file")
rival_page :: proc(since: string) -> (mx.Page, bool) {
	i := rival.polls
	rival.polls += 1
	if i < len(rival.asked) {
		copied, uncopied := strings.clone(since, context.temp_allocator)
		if uncopied != nil {return {}, false}
		rival.asked[i] = copied
	}
	events, unmade := make([]mx.Event, 1, context.temp_allocator)
	if unmade != nil {return {}, false}
	events[0] = {id = "$late", sender = "@ann:x", body = "hello"}
	if rival.moves > 0 {
		old, has_old, read := host.get_cursor(rival.store, rival.key)
		if read != .Ok {return {}, false}
		if rival.stale {old, has_old = "stale", true}
		accepted, unlisted := make([dynamic]string, context.temp_allocator)
		if unlisted != nil {return {}, false}
		if host.matrix_accept(rival.store, {"account", "!room:x"}, {key = rival.key, old = old, has_old = has_old, next = "winner"}, &accepted) != .Ok {return {}, false}
		rival.moves -= 1
	}
	return mx.Page{next = "late", events = events}, true
}

// A poll that could not be made ends the lane as a cancelled one does: no page.
@(private = "file")
rival_poll :: proc(since: string) -> (mx.Page, mx.Poll_Report) {
	refusing := Refusing{backing = context.temp_allocator, fail_at = rival.refuse_at}
	context.temp_allocator = {refusing_proc, &refusing}
	page, made := rival_page(since)
	rival.calls = refusing.calls
	if !made {
		rival.failed = true
		return {}, mx.Poll_Report{end = .Cancelled, retry_after_s = -1}
	}
	return page, mx.Poll_Report{end = .Page, retry_after_s = -1}
}

// Temporary.
@(private = "file")
position :: proc(t: ^testing.T, store: ^host.Store) -> string {
	cursor, found, status := host.get_cursor(store, rival.key)
	testing.expect(t, found && status == .Ok)
	return cursor
}

@(private = "file")
Fixture :: struct {
	root:    string,
	saved:   [512]u8, // the root again, for the look after its release
	config:  mx.Config,
	lanes:   Lanes,
	other:   host.Store,
	reached: Stop, // the last point that the setup passed
}

// Where a setup is made to give up.
@(private = "file")
Stop :: enum {
	Never,
	Rooted,
	First_Store,
	Both_Stores,
}

// Builds the fixture or releases all of it. It reports nothing, so that a
// refused setup can be the thing that a test expects.
@(private = "file")
fixture_build :: proc(f: ^Fixture, stop := Stop.Never) -> (ok: bool) {
	f^ = {}
	made, err := os.make_directory_temp("", "matrix-lane-*", context.allocator)
	if err != nil {return false}
	f.root = made
	built := false
	defer if !built {discard(f)}
	if copy(f.saved[:len(f.saved) - 1], made) != len(made) {return false}
	name, unnamed := strings.clone_to_cstring(made, context.temp_allocator)
	if unnamed != nil || posix.chmod(name, {.IRUSR, .IWUSR, .IXUSR}) != .OK {return false}
	f.reached = .Rooted
	if stop == .Rooted {return false}
	f.config = {base = "https://matrix.test", host = "matrix.test", room = "!room:x", account = "account", user = "@bot:x"}
	f.lanes.settings = {config = &f.config, root = made, open_directory = open_directory, position = "explicit"}
	mine, first := host.open_store(made, .Create, open_directory)
	if first != .Ok {return false}
	f.lanes.lanes[.Intake].store = mine
	f.reached = .First_Store
	if stop == .First_Store {return false}
	other, second := host.open_store(made, .Write, open_directory)
	if second != .Ok {return false}
	f.other = other
	f.reached = .Both_Stores
	if stop == .Both_Stores {return false}
	key := host.matrix_position_key(f.config.base, f.config.user, f.config.room)
	copied, uncopied := strings.clone(key, context.temp_allocator)
	if key == "" || uncopied != nil {return false}
	// lifetime: f owns the store and discard clears both hooks before it closes.
	rival = {store = &f.other, key = copied, moves = 1}
	test_poll = rival_poll
	built = true
	return true
}

@(private = "file")
fixture :: proc(t: ^testing.T, f: ^Fixture) -> bool {
	return testing.expect(t, fixture_build(f))
}

// Safe on a partly built and on a released fixture.
@(private = "file")
discard :: proc(f: ^Fixture) {
	// Every borrowed pointer goes before the stores and the root that it names.
	after_route_batch = nil
	test_poll = nil
	test_send = nil
	rival = {}
	sends = {}
	f.lanes.settings = {}
	for &lane in f.lanes.lanes {
		drop_list(&lane.first)
		drop_list(&lane.second)
		host.close_store(&lane.store)
	}
	host.close_store(&f.other)
	if f.root == "" {return}
	_ = os.remove_all(f.root)
	delete(f.root)
	f.root = ""
}

// The descriptor that the next open would take. It stays the same when a higher
// one is left open, so the balance is judged by the whole set.
@(private = "file")
next_descriptor :: proc(t: ^testing.T) -> posix.FD {
	null := posix.open("/dev/null", {})
	if testing.expect(t, null >= 0) {expect_closed(t, null)}
	return null
}

@(private = "file")
expect_closed :: proc(t: ^testing.T, fd: posix.FD, loc := #caller_location) {
	testing.expect_value(t, posix.close(fd), posix.result.OK, loc = loc)
}

// A second handle above the old scan limit of 1024, where the limits of the
// process permit it, else any higher one.
@(private = "file")
open_high :: proc(low: posix.FD) -> posix.FD {
	high := posix.FD(posix.fcntl(low, .DUPFD, c.int(1024)))
	if high >= 0 {return high}
	if errno := posix.errno(); errno != .EINVAL && errno != .EMFILE {return -1}
	return posix.open("/dev/null", {})
}

// The control of the balance check: a higher handle that stays while a lower one
// is released. False when a handle could not be had. Neither stays open.
@(private = "file")
higher_handle_control :: proc(t: ^testing.T, before: testfds.Snapshot, second: proc(low: posix.FD) -> posix.FD) -> bool {
	next := next_descriptor(t)
	low := posix.open("/dev/null", {})
	if low < 0 {return false}
	low_held := true
	defer if low_held {expect_closed(t, low)}
	high := second(low)
	if high < 0 {return false}
	high_held := true
	defer if high_held {expect_closed(t, high)}
	testing.expect(t, high > low)
	low_held = false
	expect_closed(t, low)
	testing.expect_value(t, next_descriptor(t), next)
	leaked, relisted := testfds.take()
	testing.expect(t, relisted && !testfds.equal(before, leaked), "a leaked higher handle passed")
	testfds.destroy(&leaked)
	high_held = false
	expect_closed(t, high)
	testing.expect(t, testfds.same(before))
	return true
}

@(private = "file")
expect_released :: proc(t: ^testing.T, f: ^Fixture, loc := #caller_location) {
	testing.expect_value(t, f.root, "", loc = loc)
	testing.expect(t, f.other.db == nil && f.lanes.lanes[.Intake].store.db == nil, loc = loc)
	testing.expect(t, f.lanes.settings.config == nil && f.lanes.settings.root == "" && f.lanes.settings.open_directory == nil, loc = loc)
	testing.expect(t, after_route_batch == nil, "the batch hook outlived the fixture", loc = loc)
	testing.expect(t, test_poll == nil && test_send == nil && rival.store == nil && rival.key == "" && sends.calls == 0, loc = loc)
	info: posix.stat_t
	gone := posix.lstat(cstring(&f.saved[0]), &info) != .OK && posix.errno() == .ENOENT
	testing.expect(t, gone, "the directory was left behind", loc = loc)
}

@(test)
a_failed_setup_keeps_nothing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows from it
	// One whole fixture first, so that what a library keeps after its first use
	// is not counted.
	warm: Fixture
	if !fixture(t, &warm) {return}
	discard(&warm)
	before, listed := testfds.take()
	if !testing.expect(t, listed, "the open descriptors were not listed") {return}
	defer testfds.destroy(&before)
	// A second handle that cannot be had leaves the first one closed.
	testing.expect(t, !higher_handle_control(t, before, proc(low: posix.FD) -> posix.FD {return -1}))
	testing.expect(t, testfds.same(before), "the first handle stayed open")
	testing.expect(t, higher_handle_control(t, before, open_high))
	// Under a low limit no real handle passes the old cutoff, so a number above
	// it is added to a list.
	above, copied := testfds.take()
	if !testing.expect(t, copied, "the open descriptors were not listed") {return}
	defer testfds.destroy(&above)
	testing.expect(t, testfds.equal(before, above))
	_, unadded := append(&above.numbers, 4096)
	testing.expect(t, unadded == nil && !testfds.equal(before, above), "a number above the old cutoff was not compared")
	for stop in ([3]Stop{.Rooted, .First_Store, .Both_Stores}) {
		f: Fixture
		testing.expect(t, !fixture_build(&f, stop))
		testing.expect_value(t, f.reached, stop)
		expect_released(t, &f)
		testing.expect(t, testfds.same(before))
		if !fixture(t, &f) {return}
		after_route_batch = watch_batch
		discard(&f)
		discard(&f)
		expect_released(t, &f)
		testing.expect(t, testfds.same(before), "the retry kept a descriptor")
	}
	// A directory callback that cannot copy its path opens nothing.
	defer paths = {}
	for refused in 1 ..= 2 {
		f: Fixture
		paths = {refuse_at = refused}
		testing.expect(t, !fixture_build(&f))
		testing.expect_value(t, paths.callbacks, refused)
		testing.expect_value(t, paths.opens, refused - 1)
		testing.expect_value(t, f.reached, refused == 1 ? Stop.Rooted : Stop.First_Store)
		expect_released(t, &f)
		testing.expect(t, testfds.same(before))
		paths = {}
		if !fixture(t, &f) {return}
		after_route_batch = watch_batch
		discard(&f)
		expect_released(t, &f)
		testing.expect(t, testfds.same(before), "the retry kept a descriptor")
	}
}

// A rival that cannot read, build or commit gives no page and moves nothing,
// and the next poll is a normal one.
@(test)
a_failed_rival_step_gives_no_page :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows from it
	refused := 0
	for point in 0 ..= 40 {
		f: Fixture
		if !fixture(t, &f) {return}
		defer discard(&f)
		// Point zero is a write that the store refuses, the others are the
		// temporary allocations of the poll.
		rival.stale = point == 0
		rival.refuse_at = point
		state: Intake_State
		testing.expect(t, !intake_step(&f.lanes, true, &state))
		if !rival.failed {
			testing.expect(t, point > 0 && rival.calls < point, "a refusal was swallowed")
			break
		}
		refused += 1
		testing.expect_value(t, halted(&f.lanes), Halt.None)
		testing.expect_value(t, rival.moves, 1)
		_, found, read := host.get_cursor(&f.other, rival.key)
		testing.expect(t, read == .Ok && !found)

		rival.stale, rival.refuse_at, rival.failed = false, 0, false
		testing.expect(t, !intake_step(&f.lanes, true, &state))
		testing.expect(t, !rival.failed)
		testing.expect_value(t, halted(&f.lanes), Halt.Cursor_Conflict)
		testing.expect_value(t, position(t, &f.other), "winner")
	}
	// The write, and at least the asked position, the event list and the read.
	testing.expect(t, refused >= 4)
}

@(test)
a_lost_position_resumes_from_the_winner :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows from it
	f: Fixture
	if !fixture(t, &f) {return}
	defer discard(&f)
	state: Intake_State
	testing.expect(t, intake_step(&f.lanes, false, &state), "the continuous lane ended")
	testing.expect_value(t, halted(&f.lanes), Halt.None)
	testing.expect_value(t, position(t, &f.other), "winner")
	testing.expect(t, intake_step(&f.lanes, false, &state))
	testing.expect(t, !rival.failed)
	testing.expect_value(t, rival.polls, 2)
	testing.expect_value(t, rival.asked[0], "explicit")
	testing.expect_value(t, rival.asked[1], "winner")
	testing.expect_value(t, position(t, &f.other), "late")
}

@(test)
a_lost_position_ends_a_once_pass_as_a_conflict :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows from it
	f: Fixture
	if !fixture(t, &f) {return}
	defer discard(&f)
	state: Intake_State
	testing.expect(t, !intake_step(&f.lanes, true, &state), "once polled again")
	testing.expect_value(t, halted(&f.lanes), Halt.Cursor_Conflict)
	testing.expect(t, !rival.failed)
	testing.expect_value(t, rival.polls, 1)
	testing.expect_value(t, position(t, &f.other), "winner")
	// Nothing of the losing page was stored.
	testing.expect_value(t, len(f.lanes.lanes[.Intake].first), 0)
	accepted, unlisted := make([dynamic]string, context.temp_allocator)
	late := host.matrix_task_id("$late")
	if !testing.expect(t, unlisted == nil && late != "") {return}
	status := host.matrix_accept(&f.other, {"account", "!room:x"}, {key = rival.key, old = "winner", has_old = true, next = "after", events = {{id = "$late", task_id = late, actor = "@ann:x", body = "hello", route = .Work}}}, &accepted)
	testing.expect_value(t, status, host.Status.Ok)
	testing.expect_value(t, len(accepted), 1)
}

@(private = "file", thread_local)
two_events: [2]mx.Event
@(private = "file", thread_local)
two_polls: int

@(private = "file")
two_poll :: proc(since: string) -> (mx.Page, mx.Poll_Report) {
	two_polls += 1
	two_events = {{id = "$one", sender = "@ann:x", body = "first"}, {id = "$two", sender = "@ann:x", body = "second"}}
	return mx.Page{next = "late", events = two_events[:]}, mx.Poll_Report{end = .Page, retry_after_s = -1}
}

// Fails one allocation of the wrapped allocator, counted from one.
@(private = "file")
Refusing :: struct {
	backing:        mem.Allocator,
	calls, fail_at: int,
}

@(private = "file")
refusing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	r := (^Refusing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		r.calls += 1
		if r.calls == r.fail_at {return nil, .Out_Of_Memory}
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Every temporary allocation of one intake step is refused in turn: the
// position key first, then each part of the page. A refused step takes nothing,
// and the retry takes both jobs once.
@(test)
an_incomplete_page_identity_takes_nothing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows from it
	f: Fixture
	if !fixture(t, &f) {return}
	defer discard(&f)
	test_poll = two_poll
	two_polls = 0
	saved := context.temp_allocator
	refused := 0
	for position in 1 ..= 500 {
		sync.atomic_store(&f.lanes.halt, u32(0))
		polls := two_polls
		state: Intake_State
		refusing := Refusing{backing = saved, fail_at = position}
		context.temp_allocator = {refusing_proc, &refusing}
		more := intake_step(&f.lanes, true, &state)
		context.temp_allocator = saved
		testing.expect(t, !more)
		if halted(&f.lanes) == .None {
			testing.expect(t, refusing.calls < position, "a refusal was swallowed")
			break
		}
		refused += 1
		// The two allocations of the key: nothing may be asked with a part of it.
		if position <= 2 {
			testing.expect_value(t, two_polls, polls)
			testing.expect_value(t, halted(&f.lanes), Halt.Memory)
		}
		testing.expect_value(t, len(f.lanes.lanes[.Intake].first), 0)
		_, found, read := host.get_cursor(&f.other, rival.key)
		testing.expect(t, read == .Ok && !found)
		for event in ([2]string{"$one", "$two"}) {
			_, missing := host.task_read(&f.other, host.matrix_task_id(event))
			testing.expect_value(t, missing, host.Status.Not_Found)
		}
	}
	testing.expect(t, refused > 4)
	testing.expect_value(t, halted(&f.lanes), Halt.None)
	testing.expect_value(t, len(f.lanes.lanes[.Intake].first), 2)
	for event in ([2]string{"$one", "$two"}) {
		job, read := host.task_read(&f.other, host.matrix_task_id(event))
		testing.expect(t, read == .Ok && job.version == 0)
	}
	testing.expect_value(t, position(t, &f.other), "late")
}

// What the delivery lane handed to the connector, attempt by attempt.
@(private = "file")
Sends :: struct {
	calls:             int,
	txn, thread, text: [2]string, // temporary allocator
	answers:           [2]mx.Send_Report,
	refuse_at:         int, // copy of the next capture to refuse, from one
	failed:            bool, // an attempt could not be captured
}

@(private = "file", thread_local)
sends: Sends

// An attempt is captured whole or not at all. One that cannot be captured is
// reported apart from the answer, which is then never a success.
@(private = "file")
fake_send :: proc(txn, thread, text: string) -> mx.Send_Report {
	i := sends.calls
	sends.calls += 1
	if i >= len(sends.answers) {return {outcome = .Refused, retry_after_s = -1}}
	refusing := Refusing{backing = context.temp_allocator, fail_at = sends.refuse_at}
	a := mem.Allocator{refusing_proc, &refusing}
	txn_copy, txn_failed := strings.clone(txn, a)
	thread_copy, thread_failed := strings.clone(thread, a)
	text_copy, text_failed := strings.clone(text, a)
	if txn_failed != nil || thread_failed != nil || text_failed != nil {
		sends.failed = true
		return {outcome = .Retry, code = .Memory, retry_after_s = -1}
	}
	sends.txn[i], sends.thread[i], sends.text[i] = txn_copy, thread_copy, text_copy
	return sends.answers[i]
}

// One queued job and the delivery lane with its own connection. The task id is
// temporary.
@(private = "file")
queue_job :: proc(t: ^testing.T, f: ^Fixture) -> (task: string, ok: bool) {
	task = host.matrix_task_id("$job")
	accepted, unlisted := make([dynamic]string, context.temp_allocator)
	if !testing.expect(t, unlisted == nil && task != "") {return "", false}
	page := host.Matrix_Page{key = rival.key, next = "n", events = {{id = "$job", task_id = task, actor = "@ann:x", thread = "$t", body = "hello", route = .Work}}}
	testing.expect_value(t, host.matrix_accept(&f.other, scope_of(&f.lanes), page, &accepted), host.Status.Ok)
	store, opened := host.open_store(f.root, .Write, open_directory)
	if !testing.expect_value(t, opened, host.Status.Ok) {return "", false}
	f.lanes.lanes[.Delivery].store = store
	return task, true
}

// Each copy of a capture is refused in turn: nothing of the attempt is kept, it
// is not counted as sent, and the next eligible one succeeds.
@(test)
a_failed_capture_is_not_a_send :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows from it
	for refused in 1 ..= 3 {
		f: Fixture
		if !fixture(t, &f) {return}
		defer discard(&f)
		_, queued := queue_job(t, &f)
		if !queued {return}
		sent := mx.Send_Report{outcome = .Sent, receipt = "$done", status = 200, retry_after_s = -1}
		sends = {answers = {sent, sent}, refuse_at = refused}
		test_send = fake_send
		state: Delivery_State
		testing.expect(t, !delivery_step(&f.lanes, true, &state))
		testing.expect(t, sends.failed)
		testing.expect_value(t, sends.txn[0], "")
		testing.expect_value(t, sends.thread[0], "")
		testing.expect_value(t, sends.text[0], "")
		testing.expect_value(t, halted(&f.lanes), Halt.Unreachable)
		row, read := host.test_send_row(&f.other, 1)
		testing.expect(t, read)
		testing.expect_value(t, row.state, "retryable_failure")
		testing.expect_value(t, row.receipt, "")

		testing.expect(t, host.test_retries_due(&f.other))
		sync.atomic_store(&f.lanes.halt, u32(0))
		sends = {answers = {sent, sent}}
		testing.expect(t, delivery_step(&f.lanes, true, &state))
		testing.expect(t, !sends.failed)
		testing.expect_value(t, sends.thread[0], "$t")
		row, read = host.test_send_row(&f.other, 1)
		testing.expect(t, read)
		testing.expect_value(t, row.state, "delivered")
	}
}

// The connector reports a message that it could not encode as Retry with
// Memory. Nothing counts as sent, and the next eligible claim hands over the
// same bytes under the same transaction id.
@(test)
a_message_that_was_not_encoded_is_sent_again_unchanged :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows from it
	f: Fixture
	if !fixture(t, &f) {return}
	defer discard(&f)
	task, queued := queue_job(t, &f)
	if !queued {return}

	sends = {answers = {
		{outcome = .Retry, code = .Memory, retry_after_s = -1},
		{outcome = .Sent, receipt = "$done", status = 200, retry_after_s = -1},
	}}
	test_send = fake_send
	state: Delivery_State
	testing.expect(t, !delivery_step(&f.lanes, true, &state))
	testing.expect_value(t, halted(&f.lanes), Halt.Unreachable)
	testing.expect_value(t, len(f.lanes.lanes[.Delivery].first), 0)
	row, read := host.test_send_row(&f.other, 1)
	testing.expect(t, read)
	testing.expect_value(t, row.state, "retryable_failure")
	testing.expect_value(t, row.receipt, "")
	testing.expect_value(t, row.generation, i64(1))

	testing.expect(t, host.test_retries_due(&f.other))
	sync.atomic_store(&f.lanes.halt, u32(0))
	testing.expect(t, delivery_step(&f.lanes, true, &state))
	testing.expect(t, !sends.failed)
	testing.expect_value(t, sends.calls, 2)
	testing.expect_value(t, sends.txn[1], sends.txn[0])
	testing.expect_value(t, sends.thread[1], sends.thread[0])
	testing.expect_value(t, sends.text[1], sends.text[0])
	testing.expect_value(t, sends.thread[0], "$t")
	expected, unmade := strings.concatenate({"task ", task, " is queued"}, context.temp_allocator)
	testing.expect(t, unmade == nil)
	testing.expect_value(t, sends.text[0], expected)
	testing.expect_value(t, len(sends.txn[0]), 64)

	// The first generation can no longer settle the row.
	_, stale := host.matrix_send_settle(&f.other, 1, 1, .Sent, "$stale", 0)
	testing.expect_value(t, stale, host.Status.Delivery_Fence)
	row, read = host.test_send_row(&f.other, 1)
	testing.expect(t, read)
	testing.expect_value(t, row.state, "delivered")
	testing.expect_value(t, row.receipt, "$done")
	testing.expect_value(t, row.generation, i64(2))
	if testing.expect_value(t, len(f.lanes.lanes[.Delivery].first), 1) {
		testing.expect_value(t, f.lanes.lanes[.Delivery].first[0], "outbox-1")
	}
	// One final receipt: nothing is left to send.
	testing.expect(t, !delivery_step(&f.lanes, true, &state))
	testing.expect_value(t, sends.calls, 2)
}

@(private = "file", thread_local)
refused_since: [2]string // temporary allocator
@(private = "file", thread_local)
refused_polls: int
@(private = "file", thread_local)
refuse_next: bool

// A refused continuation that carries a page nothing may use, then, for the same
// position, a good page. The first call cancels nothing and waits for nothing.
@(private = "file")
refusing_server :: proc(since: string) -> (mx.Page, mx.Poll_Report) {
	if refused_polls < len(refused_since) {
		copied, uncopied := strings.clone(since, context.temp_allocator)
		if uncopied == nil {refused_since[refused_polls] = copied}
	}
	refused_polls += 1
	@(static) sentinel, good: [1]mx.Event
	sentinel = {{id = "$refused", sender = "@ann:x", body = "never"}}
	good = {{id = "$job", sender = "@ann:x", body = "hello"}}
	if refuse_next {
		return mx.Page{next = "sentinel", events = sentinel[:]}, mx.Poll_Report{end = .Retry, retry_after_s = -1}
	}
	return mx.Page{next = "after", events = good[:]}, mx.Poll_Report{end = .Page, retry_after_s = -1}
}

// A refused page saves nothing: no position, report, task or outbox row, once
// and continuous. After a reopen the same position is asked again, one job is
// made and the position advances once, also when that page is replayed.
@(test)
a_refused_continuation_saves_nothing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows from it
	f: Fixture
	if !fixture(t, &f) {return}
	defer discard(&f)
	defer {refused_since, refused_polls, refuse_next = {}, 0, false}
	f.lanes.settings.position = ""
	accepted, unlisted := make([dynamic]string, context.temp_allocator)
	if !testing.expect(t, unlisted == nil) {return}
	seeded := host.matrix_accept(&f.other, {"account", "!room:x"}, {key = rival.key, next = "seed"}, &accepted)
	if !testing.expect_value(t, seeded, host.Status.Ok) {return}
	test_poll = refusing_server
	refuse_next = true

	refused_job := host.matrix_task_id("$refused")
	for once in ([2]bool{true, false}) {
		// The continuous lane would back off. A cancelled lane does not wait.
		if !once {transport.cancel(&f.lanes.cancel)}
		state: Intake_State
		testing.expect_value(t, intake_step(&f.lanes, once, &state), !once)
		testing.expect_value(t, halted(&f.lanes), Halt.Unreachable)
		testing.expect_value(t, position(t, &f.other), "seed")
		testing.expect_value(t, len(f.lanes.lanes[.Intake].first), 0)
		testing.expect_value(t, len(f.lanes.lanes[.Intake].second), 0)
		_, task := host.task_read(&f.other, refused_job)
		testing.expect_value(t, task, host.Status.Not_Found)
		waiting, looked := host.matrix_send_waiting(&f.other, {"account", "!room:x"})
		testing.expect(t, looked == .Ok && !waiting)
	}

	host.close_store(&f.lanes.lanes[.Intake].store)
	reopened, status := host.open_store(f.root, .Write, open_directory)
	if !testing.expect_value(t, status, host.Status.Ok) {return}
	f.lanes.lanes[.Intake].store = reopened
	f.lanes.cancel = {}
	sync.atomic_store(&f.lanes.halt, u32(Halt.None))
	refuse_next, refused_polls = false, 0
	state: Intake_State
	testing.expect(t, !intake_step(&f.lanes, true, &state))
	testing.expect_value(t, refused_since[0], "seed")
	testing.expect_value(t, position(t, &f.other), "after")
	testing.expect_value(t, len(f.lanes.lanes[.Intake].first), 1)
	// The same page again, asked with --cursor from the old position.
	f.lanes.settings.position = "seed"
	replayed: Intake_State
	testing.expect(t, !intake_step(&f.lanes, true, &replayed))
	testing.expect_value(t, halted(&f.lanes), Halt.None)
	testing.expect_value(t, position(t, &f.other), "after")
	testing.expect_value(t, len(f.lanes.lanes[.Intake].first), 1)
	ids, listed := host.matrix_route_waiting(&f.other, {"account", "!room:x"}, `{"body":"","workflow":"w"}`)
	if testing.expect_value(t, listed, host.Status.Ok) && testing.expect_value(t, len(ids), 1) {
		testing.expect_value(t, ids[0], "$job")
	}
}

@(private = "file")
ROUTING :: `{"body":"","workflow":"w"}`

// What the batches of one routing showed.
@(private = "file")
Batches :: struct {
	count:        int,
	peak:         uint,
	cancel_after: int, // zero never
}

@(private = "file", thread_local)
batches: Batches

@(private = "file")
watch_batch :: proc(l: ^Lanes, scratch_used: uint) {
	batches.count += 1
	batches.peak = max(batches.peak, scratch_used)
	if batches.count == batches.cancel_after {transport.cancel(&l.cancel)}
}

// count jobs with ids of one width, accepted in pages of one batch.
@(private = "file")
seed_jobs :: proc(t: ^testing.T, store: ^host.Store, count: int) -> bool {
	for first := 0; first < count; first += host.MATRIX_ROUTE_BATCH {
		size := min(count - first, host.MATRIX_ROUTE_BATCH)
		events: [host.MATRIX_ROUTE_BATCH]host.Matrix_Event
		for i in 0 ..< size {
			id := fmt.tprintf("$%06d", first + i)
			events[i] = {id = id, task_id = host.matrix_task_id(id), actor = "@ann:x", body = fmt.tprintf("b%06d", first + i), route = .Work}
		}
		old := fmt.tprintf("p%d", first)
		page := host.Matrix_Page{"seed", old, first > 0, fmt.tprintf("p%d", first + host.MATRIX_ROUTE_BATCH), events[:size]}
		accepted, unlisted := make([dynamic]string, context.temp_allocator)
		if !testing.expect(t, unlisted == nil) {return false}
		if !testing.expect_value(t, host.matrix_accept(store, {"account", "!room:x"}, page, &accepted), host.Status.Ok) {return false}
		if !testing.expect_value(t, len(accepted), size) {return false}
	}
	return true
}

// The scratch of routing does not grow with the backlog, the once report owns
// its ids in order after every reset, every body survives and a cancelled lane
// starts no further batch.
@(test)
routing_holds_one_batch :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows from it
	one_batch: uint
	for count in ([4]int{200, 199, 201, 1000}) {
		for once in ([2]bool{false, true}) {
			f: Fixture
			if !fixture(t, &f) {return}
			defer discard(&f)
			f.lanes.settings.routing = ROUTING
			if !seed_jobs(t, &f.other, count) {return}
			defer batches = {}
			after_route_batch = watch_batch
			testing.expect(t, route(&f.lanes, once))
			// A full last batch is followed by an empty one.
			testing.expect_value(t, batches.count, count / host.MATRIX_ROUTE_BATCH + 1)
			if count == 200 {one_batch = max(one_batch, batches.peak)}
			testing.expectf(t, batches.peak > 0 && batches.peak <= one_batch, "%d jobs held %d bytes, one batch %d", count, batches.peak, one_batch)
			report := f.lanes.lanes[.Intake].second[:]
			testing.expect_value(t, len(report), once ? count : 0)
			for id, i in report {
				testing.expect_value(t, id, fmt.tprintf("$%06d", i))
			}
			for i in ([3]int{0, count / 2, count - 1}) {
				start, status := host.dispatch_preview(&f.other, host.matrix_task_id(fmt.tprintf("$%06d", i)))
				testing.expect_value(t, status, host.Status.Ok)
				testing.expect_value(t, start.payload, fmt.tprintf(`{{"body":"b%06d","workflow":"w"}}`, i))
			}
		}
	}

	// Cancellation between batches.
	{
		f: Fixture
		if !fixture(t, &f) {return}
		defer discard(&f)
		f.lanes.settings.routing = ROUTING
		if !seed_jobs(t, &f.other, 450) {return}
		defer batches = {}
		batches = {cancel_after = 1}
		after_route_batch = watch_batch
		testing.expect(t, route(&f.lanes, true))
		testing.expect_value(t, batches.count, 1)
		testing.expect_value(t, len(f.lanes.lanes[.Intake].second), 200)
		ids, listed := host.list_dispatchable(&f.other)
		testing.expect(t, listed == .Ok && len(ids) == 200)
	}

	// The report cannot take an id.
	{
		refusing := Refusing{backing = context.allocator, fail_at = 1}
		f: Fixture
		if !fixture(t, &f) {return}
		defer discard(&f)
		f.lanes.settings.routing = ROUTING
		if !seed_jobs(t, &f.other, 450) {return}
		defer batches = {}
		after_route_batch = watch_batch
		f.lanes.lanes[.Intake].second.allocator = {refusing_proc, &refusing}
		testing.expect(t, !route(&f.lanes, true))
		testing.expect_value(t, halted(&f.lanes), Halt.Memory)
		testing.expect_value(t, batches.count, 1)
		testing.expect_value(t, len(f.lanes.lanes[.Intake].second), 0)
	}
}
