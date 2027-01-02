#+test
#+build darwin
package workcli

import "core:crypto/ed25519"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import tp "../topics"
import ts "../topics/store"
import wb "../workboard"
import bs "../workboard/store"

@(private = "file")
Inspect_Lease_Fixture :: struct {
	policy: Scoped_Lease_Pin,
	row: Delegation_Inspect_Row,
	rows, launches: int,
	now: u64,
}

@(private = "file")
Scoped_Lease_Pin :: struct {device, inode, revision: u64}

@(private = "file")
inspection_scope :: proc(user: rawptr, p: ts.Scoped_Policy) {
	(^Inspect_Lease_Fixture)(user).policy = {p.device, p.inode, u64(p.revision)}
}

@(private = "file")
inspection_read_lease :: proc(user: rawptr, row: Delegation_Inspect_Row) -> bool {
	f := (^Inspect_Lease_Fixture)(user)
	f.row = row
	f.rows += 1
	return true
}

@(test)
inspection_monitor_requires_current_topic_task_name_attempt_and_epoch :: proc(t: ^testing.T) {
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil) {return}
	pattern: [1024]u8
	used := len(fmt.bprintf(pattern[:len(pattern) - 1], "%s/inspection-lease.XXXXXXXX", string(tmp)))
	if !testing.expect(t, used < len(pattern) - 1 && posix.mkdtemp(raw_data(pattern[:])) != nil) {return}
	root := string(pattern[:used])
	defer os.remove_all(root)
	board, topics := fmt.tprintf("%s/board", root), fmt.tprintf("%s/topics", root)
	paths := [2]string{board, topics}
	for path in paths {
		// The fixture owns this path, below the mkdtemp directory.
		cpath := strings.clone_to_cstring(path, context.temp_allocator)
		if !testing.expect(t, posix.mkdir(cpath, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	}
	bfd, board_ok := open_board_dir(board)
	if !testing.expect(t, board_ok) {return}
	defer posix.close(posix.FD(bfd))
	tfd, topics_ok := open_board_dir(topics)
	if !testing.expect(t, topics_ok) {return}
	defer posix.close(posix.FD(tfd))
	store, why := bs.open(bfd)
	if !testing.expect_value(t, why, wb.Reason.None) {return}
	defer bs.close(store)
	topic, valid := wb.topic_make(tp.GENERAL_ID)
	if !testing.expect(t, valid) {return}
	bot :: tp.MainBot_ID(14)
	if !testing.expect_value(t, ts.seed_default(tfd, bot), tp.Reason.None) {return}
	current := posix.time(nil)
	if !testing.expect(t, current > 0) {return}
	fixture := Inspect_Lease_Fixture{now = u64(current)}
	if !testing.expect_value(t, ts.with_policy(tfd, bot, topic, &fixture, inspection_scope), tp.Reason.None) {return}
	created := bs.apply(store, 0, wb.Create{topic = topic, kind = .Task, title = "Offline lease fixture"})
	if !testing.expect_value(t, created.reason, wb.Reason.None) {return}
	todo := bs.apply(store, created.version, wb.Set_Status{id = created.task, status = .Todo, expected_revision = 0})
	if !testing.expect_value(t, todo.reason, wb.Reason.None) {return}
	state, loaded := bs.snapshot(store)
	if !testing.expect_value(t, loaded, wb.Reason.None) {return}
	defer wb.state_release(&state)
	at := wb.find_task(&state, created.task)
	if !testing.expect(t, at >= 0) {return}
	task := &state.tasks[at]
	owner, worker, reviewer := actor_make(41), actor_make(42), actor_make(43)
	name, _ := wb.name_make("inspection")
	payload := transmute([]u8)string("offline fixture")
	pre, pre_why := wb.predecessors(&state, created.task)
	if !testing.expect_value(t, pre_why, wb.Reason.None) {return}
	req := wb.Request{
		action = .Assign, topic = topic, task = created.task, actor = owner.key,
		nonce = STORE_NONCE, device = state.handover.device, inode = state.handover.inode,
		version = state.version, revision = task.revision, content = wb.task_content(task),
		worker = worker.key, reviewer = reviewer.key, payload = payload,
		delegation = {
			present = true, route = .Delegate, bot = u64(bot), name = name, id = {0 = 1},
			owner = owner.key, deadline = fixture.now + 600, edit_version = task.edit_version,
			topic_device = fixture.policy.device, topic_inode = fixture.policy.inode,
			policy = fixture.policy.revision, snapshot = wb.snapshot_digest(payload, pre),
		},
	}
	canonical := wb.request_canonical(&req, context.temp_allocator)
	signature: wb.Signature
	ed25519.sign(&owner.priv, canonical, signature[:])
	seeded := bs.delegation_apply(store, tfd, req.version, req, signature, &fixture,
		proc(user: rawptr) -> (u64, bool) {return (^Inspect_Lease_Fixture)(user).now, true},
		proc(user: rawptr, input, out: []u8) -> (int, bool) {
			(^Inspect_Lease_Fixture)(user).launches += 1
			return 0, false
		})
	if !testing.expect(t, seeded.policy == .None && seeded.result.reason == .None) {return}
	read := Delegation_Inspection{user = &fixture, emit = inspection_read_lease}
	if !testing.expect_value(t, inspect_delegation(board, topics, u64(bot), topic, &read), Delegation_Inspect_Status.Ready) {return}
	if !testing.expect(t, fixture.rows == 1 && fixture.row.epoch > 0 && fixture.row.attempt > 0) {return}
	read.selected = fixture.row
	testing.expect_value(t, inspect_delegation(board, topics, u64(bot), topic, &read), Delegation_Inspect_Status.Ready)
	testing.expect_value(t, fixture.row.phase, "active")
	testing.expect_value(t, fixture.rows, 2)
	read.selected.epoch += 1
	testing.expect_value(t, inspect_delegation(board, topics, u64(bot), topic, &read), Delegation_Inspect_Status.Stale)
	testing.expect_value(t, inspect_delegation(board, topics, u64(bot) + 1, topic, &read), Delegation_Inspect_Status.Refused)
	testing.expect(t, fixture.rows == 2 && fixture.launches == 0)
	after, again := bs.snapshot(store)
	defer wb.state_release(&after)
	testing.expect(t, again == .None && after.version == seeded.result.version)
}
