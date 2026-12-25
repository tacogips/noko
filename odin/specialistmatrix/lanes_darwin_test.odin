#+test
#+build darwin
// The intake lane against a real store and a poll that the test answers. Run
// below a private TMPDIR: the store refuses a folder that others can write.
package specialist_matrix

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import mx "../connectors/matrix"
import host "../specialisthost"

@(private = "file")
Rival :: struct {
	// lifetime: the test that installs test_poll owns both and clears it first
	store:  ^host.Store,
	key:    string,
	moves:  int, // polls during which the rival still moves the position
	asked:  [4]string,
	polls:  int,
}

@(private = "file", thread_local)
rival: Rival

@(private = "file")
open_directory :: proc(path: string) -> i32 {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	return i32(posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
}

// Answers one page that advances from since. While moves is left, another
// connection commits its own position before the answer arrives.
@(private = "file")
rival_poll :: proc(since: string) -> (mx.Page, mx.Poll_Report) {
	if rival.polls < len(rival.asked) {rival.asked[rival.polls] = strings.clone(since, context.temp_allocator)}
	rival.polls += 1
	if rival.moves > 0 {
		rival.moves -= 1
		old, has_old, _ := host.get_cursor(rival.store, rival.key)
		accepted := make([dynamic]string, context.temp_allocator)
		_ = host.matrix_accept(rival.store, {"account", "!room:x"}, {key = rival.key, old = old, has_old = has_old, next = "winner"}, &accepted)
	}
	events := make([]mx.Event, 1, context.temp_allocator)
	events[0] = {id = "$late", sender = "@ann:x", body = "hello"}
	return mx.Page{next = "late", events = events}, mx.Poll_Report{end = .Page, retry_after_s = -1}
}

@(private = "file")
position :: proc(t: ^testing.T, store: ^host.Store) -> string {
	cursor, found, status := host.get_cursor(store, rival.key)
	testing.expect(t, found && status == .Ok)
	return strings.clone(cursor, context.temp_allocator)
}

@(private = "file")
Fixture :: struct {
	root:   string,
	config: mx.Config,
	lanes:  Lanes,
	other:  host.Store,
}

@(private = "file")
fixture :: proc(t: ^testing.T, f: ^Fixture) -> bool {
	made, err := os.make_directory_temp("", "matrix-lane-*", context.allocator)
	if !testing.expect(t, err == nil) {return false}
	f.root = made
	name := strings.clone_to_cstring(made, context.temp_allocator)
	testing.expect(t, posix.chmod(name, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	f.config = {base = "https://matrix.test", host = "matrix.test", room = "!room:x", account = "account", user = "@bot:x"}
	f.lanes.settings = {config = &f.config, root = made, open_directory = open_directory, position = "explicit"}
	mine, first := host.open_store(made, .Create, open_directory)
	if !testing.expect_value(t, first, host.Status.Ok) {return false}
	f.lanes.lanes[.Intake].store = mine
	other, second := host.open_store(made, .Write, open_directory)
	if !testing.expect_value(t, second, host.Status.Ok) {return false}
	f.other = other
	rival = {store = &f.other, key = strings.clone(host.matrix_position_key(f.config.base, f.config.user, f.config.room), context.temp_allocator), moves = 1}
	test_poll = rival_poll
	return true
}

@(private = "file")
discard :: proc(f: ^Fixture) {
	test_poll = nil
	rival = {}
	drop_list(&f.lanes.lanes[.Intake].first)
	drop_list(&f.lanes.lanes[.Intake].second)
	host.close_store(&f.other)
	host.close_store(&f.lanes.lanes[.Intake].store)
	_ = os.remove_all(f.root)
	delete(f.root)
}

@(test)
a_lost_position_resumes_from_the_winner :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture(t, &f) {return}
	defer discard(&f)
	state: Intake_State
	testing.expect(t, intake_step(&f.lanes, false, &state), "the continuous lane ended")
	testing.expect_value(t, halted(&f.lanes), Halt.None)
	testing.expect_value(t, position(t, &f.other), "winner")
	testing.expect(t, intake_step(&f.lanes, false, &state))
	testing.expect_value(t, rival.polls, 2)
	testing.expect_value(t, rival.asked[0], "explicit")
	testing.expect_value(t, rival.asked[1], "winner")
	testing.expect_value(t, position(t, &f.other), "late")
	free_all(context.temp_allocator)
}

@(test)
a_lost_position_ends_a_once_pass_as_a_conflict :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture(t, &f) {return}
	defer discard(&f)
	state: Intake_State
	testing.expect(t, !intake_step(&f.lanes, true, &state), "once polled again")
	testing.expect_value(t, halted(&f.lanes), Halt.Cursor_Conflict)
	testing.expect_value(t, rival.polls, 1)
	testing.expect_value(t, position(t, &f.other), "winner")
	// Nothing of the losing page was stored.
	testing.expect_value(t, len(f.lanes.lanes[.Intake].first), 0)
	accepted := make([dynamic]string, context.temp_allocator)
	status := host.matrix_accept(&f.other, {"account", "!room:x"}, {key = rival.key, old = "winner", has_old = true, next = "after", events = {{id = "$late", task_id = host.matrix_task_id("$late"), actor = "@ann:x", body = "hello", route = .Work}}}, &accepted)
	testing.expect_value(t, status, host.Status.Ok)
	testing.expect_value(t, len(accepted), 1)
	free_all(context.temp_allocator)
}
