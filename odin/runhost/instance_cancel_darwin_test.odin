#+build darwin
#+test
package runhost

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// pinned_cancel_checked and pinned_terminal over private stores. Every run is a real one of the
// ordinary driver; an interrupted one is committed and has no owner.

@(private = "file")
PIN_RUN :: u64(77)
@(private = "file")
PIN_HOST :: "/h-000000000000004d"
@(private = "file")
PIN_JOURNAL :: "/000000000000004d"

@(private = "file")
Pin_Store :: struct {
	root:               string, // borrows the caller's buffer
	revision, instance: [32]u8,
}

// bar_snapshot with another literal, so another definition.
@(private = "file")
other_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	out := bar_snapshot(ctx, path, a)
	if out.status != .Ok {return out}
	at := strings.index(string(out.bytes), `"go"`)
	if at < 0 {return {status = .Io}}
	out.bytes[at + 1] = 'n'
	return out
}

@(private = "file")
pin_fixture :: proc(
	t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8, suffix: string, interrupted: bool,
	snapshot: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot = bar_snapshot,
) -> (f: Pin_Store, ok: bool) {
	f.root = fixture_store(t, buf, suffix)
	source := snapshot(nil, "", context.temp_allocator)
	if !testing.expect_value(t, source.status, fr.Snapshot_Status.Ok) {return}
	f.revision, f.instance, ok = pinned_digests(source.bytes, context.temp_allocator)
	if !testing.expect(t, ok) {return}
	held := pe_names()
	defer pe_names_release(&held)
	receipt, named := pin_receipt_name(&held, f.root)
	if !testing.expect(t, named) {return f, false}
	// Receipt_Failure_Ctx starts with the Bar_Ctx that bar_write and bar_hit read.
	c := Receipt_Failure_Ctx{root = f.root}
	platform := Platform{
		ctx = &c, write = bar_write, snapshot = snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
		barrier = receipt_failure_barrier if interrupted else bar_hit,
	}
	req, kind := parse_request("run", {"--store", f.root, "--run-id", "77", "wf.json"})
	if !testing.expect_value(t, kind, Parse_Kind.Ok) {return f, false}
	out: Report
	code := execute(req, platform, context.allocator, &out)
	if !interrupted {
		ok = testing.expect(t, code == 0 && out.view.has_terminal && out.view.terminal.cause == .Succeeded)
		return
	}
	done, refused := receipt_obstruction_result(&c, receipt, pin_remove_dir)
	if !testing.expect(t, !refused, "obstruction path did not fit") {return f, false}
	ok = testing.expect(t, done)
	return
}

@(private = "file")
pin_remove_dir :: proc(path: cstring) -> bool {
	return posix.rmdir(path) == .OK
}

@(private = "file")
pin_quiet :: proc(ctx: rawptr = nil, wait: proc(ctx: rawptr, ms: u64) = fake_wait) -> Platform {
	return {
		ctx = ctx, arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled, wait_ms = wait,
		now_ms = fake_now, boot_uuid = fake_boot,
	}
}

@(private = "file")
pin_cancel :: proc(f: Pin_Store, pin: Plan_Pin, platform: Platform) -> Pinned_Cancel {
	return cancel_request(f.root, PIN_RUN, pin, platform, context.allocator)
}

@(private = "file")
Instance_Receipt_Move :: struct {
	parent, parked: cstring,
	moved, replaced: bool,
}

@(private = "file")
move_before_instance_receipt :: proc(ctx: rawptr, point: Barrier_Point) {
	if point != .Before_Initial_Receipt {return}
	move := (^Instance_Receipt_Move)(ctx)
	move.moved = posix.rename(move.parent, move.parked) == 0
	if move.moved {
		move.replaced = posix.mkdir(move.parent, {.IRUSR, .IWUSR, .IXUSR}) == .OK
	}
}

@(test)
instance_initial_receipt_follows_the_selected_journal_when_parent_moves :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [posix.PATH_MAX + 1]u8
	parent := fixture_store(t, &buf, "/rh-receipt-move-XXXXXX")
	run := strings.concatenate({parent, "/run-77"}, context.temp_allocator)
	run_path := strings.clone_to_cstring(run, context.temp_allocator)
	if !testing.expect(t, posix.mkdir(run_path, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	move := Instance_Receipt_Move{
		parent = strings.clone_to_cstring(parent, context.temp_allocator),
		parked = strings.clone_to_cstring(strings.concatenate({parent, ".parked"}, context.temp_allocator), context.temp_allocator),
	}
	info: posix.stat_t
	if !testing.expect(t, posix.lstat(move.parent, &info) == .OK) {return}
	pin := Instance_Root_Pin{u64(u32(info.st_dev)), u64(info.st_ino)}
	req, kind := parse_request("run", {"--store", run, "--run-id", "77", "wf.json"})
	if !testing.expect_value(t, kind, Parse_Kind.Ok) {return}
	platform := pin_quiet(&move)
	platform.snapshot = bar_snapshot
	platform.barrier = move_before_instance_receipt
	out: Report
	code := execute_with_host(req, platform, nil, context.allocator, &out, nil, instance_parent = pin)
	testing.expect(t, code == 1 && report_code(&out) == "ownership_lost_validate")
	if !testing.expect(t, move.moved && move.replaced) {return}
	if !testing.expect(t, posix.lstat(move.parent, &info) == .OK) {return}
	replacement := Instance_Root_Pin{u64(u32(info.st_dev)), u64(info.st_ino)}
	if !testing.expect(t, posix.rmdir(move.parent) == .OK && posix.rename(move.parked, move.parent) == 0) {return}
	receipt, reason := session_read(run, PIN_RUN)
	if !testing.expect_value(t, reason, st.Reason.None) {return}
	testing.expect(t, receipt.revision == 1 && receipt.terminal.cause == .None)
	source := bar_snapshot(nil, "", context.temp_allocator)
	if !testing.expect_value(t, source.status, fr.Snapshot_Status.Ok) {return}
	revision, instance, ok := pinned_digests(source.bytes, context.temp_allocator)
	if !testing.expect(t, ok) {return}
	testing.expect_value(t, pinned_cancel_checked(run, PIN_RUN, revision, instance, context.allocator, replacement),
		Pinned_Cancel.Unavailable)
	after, read := session_read(run, PIN_RUN)
	testing.expect_value(t, read, st.Reason.None)
	testing.expect_value(t, after, receipt)
}

// The pins that name another plan under the same run id.
@(private = "file")
other_pins :: proc(f: Pin_Store) -> [2]Plan_Pin {
	out := [2]Plan_Pin{{f.revision, f.instance}, {f.revision, f.instance}}
	out[0].revision[0] ~= 1
	out[1].instance[0] ~= 1
	return out
}

@(test)
a_checked_cancel_leaves_another_plan_untouched :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [posix.PATH_MAX + 1]u8
	f, ok := pin_fixture(t, &buf, "/rh-cancel-pin-XXXXXX", true)
	if !ok {return}
	right := Plan_Pin{f.revision, f.instance}

	// No owner: nothing at all is written.
	before, snapped := pe_tree(f.root)
	if !testing.expect(t, snapped) {return}
	for pin in other_pins(f) {
		testing.expect_value(t, pin_cancel(f, pin, pin_quiet()), Pinned_Cancel.Failed)
		pe_expect_tree(t, before, f.root)
	}

	root_fd, device, inode, reason := walk_root(f.root)
	if !testing.expect_value(t, reason, st.Reason.None) {return}
	defer close_fd(root_fd)
	host, host_reason := open_named_dir(root_fd, PIN_HOST[1:])
	if !testing.expect_value(t, host_reason, st.Reason.None) {return}
	defer close_fd(host)

	// The same binding, but of a generation that does not bind the instance.
	binding: [BINDING_BYTES]u8
	n, read := read_private_file(host, "binding", binding[:], BINDING_BYTES, device)
	info, decoded := decode_binding_info(binding[:])
	if !testing.expect(t, read == .None && n == BINDING_BYTES && decoded && selected_plan_matches(info, PIN_RUN, right)) {return}
	legacy := info
	legacy.version = .Legacy
	testing.expect(t, !selected_plan_matches(legacy, PIN_RUN, right), "another binding version matched")
	testing.expect(t, !selected_plan_matches(info, PIN_RUN + 1, right), "another run matched")

	// A live owner: a foreign pin places no marker, the selected one does.
	owner: st.Owner
	token, status := st.acquire(&owner, root_fd, device, inode)
	if !testing.expect_value(t, status.reason, st.Reason.None) {return}
	for pin in other_pins(f) {
		testing.expect_value(t, pin_cancel(f, pin, pin_quiet()), Pinned_Cancel.Failed)
		testing.expect(t, pe_lookup(posix.FD(host), "cancel") == .Absent, "a marker for another plan")
	}
	testing.expect_value(t, pin_cancel(f, right, pin_quiet()), Pinned_Cancel.Requested)
	testing.expect_value(t, pe_lookup(posix.FD(host), "cancel"), Pe_Lookup.Present)
	testing.expect_value(t, st.close(&owner, token).reason, st.Reason.None)

	// No owner: the selected plan is cancelled.
	testing.expect_value(t, pin_cancel(f, right, pin_quiet()), Pinned_Cancel.Settled)
	testing.expect_value(t, pinned_observe(f.root, PIN_RUN, f.revision, f.instance), Pinned_End.Cancelled)
}

@(test)
a_checked_cancel_after_completion_is_settled :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [posix.PATH_MAX + 1]u8
	f, ok := pin_fixture(t, &buf, "/rh-cancel-done-XXXXXX", false)
	if !ok {return}
	before, snapped := pe_tree(f.root)
	if !testing.expect(t, snapped) {return}
	for pin in other_pins(f) {testing.expect_value(t, pin_cancel(f, pin, pin_quiet()), Pinned_Cancel.Failed)}
	testing.expect_value(t, pin_cancel(f, {f.revision, f.instance}, pin_quiet()), Pinned_Cancel.Settled)
	testing.expect_value(t, pinned_observe(f.root, PIN_RUN, f.revision, f.instance), Pinned_End.Completed)
	pe_expect_tree(t, before, f.root)
}

@(test)
instance_stop_acknowledges_the_marker_before_waiting_for_the_owner :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [posix.PATH_MAX + 1]u8
	f, ok := pin_fixture(t, &buf, "/rh-instance-stop-XXXXXX", true)
	if !ok {return}
	parent_path, err := strings.clone_to_cstring(f.root[:strings.last_index(f.root, "/")], context.temp_allocator)
	if !testing.expect(t, err == nil) {return}
	info: posix.stat_t
	if !testing.expect(t, posix.lstat(parent_path, &info) == .OK) {return}
	parent := Instance_Root_Pin{u64(u32(info.st_dev)), u64(info.st_ino)}
	pin := Plan_Pin{f.revision, f.instance}
	before, snapped := pe_tree(f.root)
	if !testing.expect(t, snapped) {return}
	wrong_parent := parent
	wrong_parent.inode ~= 1
	testing.expect_value(t, pinned_request_cancel(f.root, PIN_RUN, pin.revision, pin.instance,
		context.allocator, wrong_parent), Pinned_Cancel.Unavailable)
	pe_expect_tree(t, before, f.root)

	root_fd, device, inode, walked := walk_root(f.root)
	if !testing.expect_value(t, walked, st.Reason.None) {return}
	defer close_fd(root_fd)
	owner: st.Owner
	token, acquired := st.acquire_existing(&owner, root_fd, device, inode)
	if !testing.expect_value(t, acquired.reason, st.Reason.None) {return}
	swap := Pin_Swap{owner = &owner, token = token}
	defer if !swap.done {_ = st.close(&owner, token)}
	names := pe_names()
	defer pe_names_release(&names)
	marker := pe_cname(&names, pe_name(&names, f.root, PIN_HOST, "/cancel"))
	if !testing.expect(t, names.ok) {return}
	for wrong in other_pins(f) {
		testing.expect_value(t, pinned_request_cancel(f.root, PIN_RUN, wrong.revision, wrong.instance,
			context.allocator, parent), Pinned_Cancel.Failed)
	}
	testing.expect_value(t, pe_lookup(posix.AT_FDCWD, marker), Pe_Lookup.Absent)

	// A wait would hand off the owner lock and let the cancel settle inline.
	// The explicit desktop request must return while the lock is still held.
	got := cancel_request(f.root, PIN_RUN, pin, pin_quiet(&swap, swap_on_wait),
		context.allocator, parent, request_only = true)
	testing.expect_value(t, got, Pinned_Cancel.Requested)
	if !testing.expect(t, !swap.done, "desktop stop waited for the owner") {return}
	testing.expect_value(t, pe_lookup(posix.AT_FDCWD, marker), Pe_Lookup.Present)
	closed := st.close(&owner, token)
	swap.done = true
	if !testing.expect_value(t, closed.reason, st.Reason.None) {return}
	testing.expect_value(t, pinned_request_cancel(f.root, PIN_RUN, pin.revision, pin.instance,
		context.allocator, parent), Pinned_Cancel.Settled)
	testing.expect_value(t, pinned_terminal(f.root, PIN_RUN, pin.revision, pin.instance, parent).end, Pinned_End.Cancelled)
}

// Each fixture takes all of its names before it moves, inspects or installs
// anything. They are borrowed from n.
@(private = "file")
pin_receipt_name :: proc(n: ^Pe_Names, root: string) -> (cstring, bool) {
	out := pe_cname(n, pe_name(n, root, PIN_HOST, "/receipt"))
	return out if n.ok else nil, n.ok
}

@(private = "file")
Pin_Lock :: struct {
	lock, aside: cstring,
	journal:     string,
}

@(private = "file")
pin_lock_names :: proc(n: ^Pe_Names, root: string) -> (Pin_Lock, bool) {
	out := Pin_Lock{
		lock = pe_cname(n, pe_name(n, root, "/owner.lock")),
		aside = pe_cname(n, pe_name(n, root, "/owner.aside")),
		journal = pe_name(n, root, PIN_JOURNAL),
	}
	return out if n.ok else Pin_Lock{}, n.ok
}

@(private = "file")
Pin_Moves :: struct {
	here, there, journal, other_journal: string,
	moves:                               [4][2]cstring,
	marker:                              cstring, // of the original host once moved
}

// Host and journal of root move aside and those of other take their names.
@(private = "file")
pin_move_names :: proc(n: ^Pe_Names, root, other: string) -> (Pin_Moves, bool) {
	out := Pin_Moves{
		here = pe_name(n, root, PIN_HOST),
		there = pe_name(n, other, PIN_HOST),
		journal = pe_name(n, root, PIN_JOURNAL),
		other_journal = pe_name(n, other, PIN_JOURNAL),
	}
	out.moves = {
		{pe_cname(n, out.here), pe_cname(n, pe_name(n, root, "/h-aside"))},
		{pe_cname(n, out.there), pe_cname(n, out.here)},
		{pe_cname(n, out.journal), pe_cname(n, pe_name(n, root, "/j-aside"))},
		{pe_cname(n, out.other_journal), pe_cname(n, out.journal)},
	}
	out.marker = pe_cname(n, pe_name(n, root, "/h-aside/cancel"))
	return out if n.ok else Pin_Moves{}, n.ok
}

@(private = "file")
Pin_Head :: struct {head, journal, aside: cstring}

@(private = "file")
pin_head_names :: proc(n: ^Pe_Names, root: string) -> (Pin_Head, bool) {
	journal := pe_name(n, root, PIN_JOURNAL)
	out := Pin_Head{
		head = pe_cname(n, pe_name(n, journal, "/journal")),
		journal = pe_cname(n, journal),
		aside = pe_cname(n, pe_name(n, root, "/aside")),
	}
	return out if n.ok else Pin_Head{}, n.ok
}

@(private = "file")
Pin_Swap :: struct {
	owner:        ^st.Owner, // lifetime: the test's local
	token:        u64,
	moves:        [4][2]cstring, // lifetime: the test's Pe_Names, past the last wait
	count:        int,
	done, moved:  bool,
	closed:       bool,
}

// While the canceller waits, the names are moved and then the owner ends.
@(private = "file")
swap_on_wait :: proc(ctx: rawptr, ms: u64) {
	s := (^Pin_Swap)(ctx)
	if s.done {return}
	s.done = true
	s.moved = true
	for move in s.moves[:s.count] {
		s.moved = s.moved && posix.rename(move[0], move[1]) == 0
	}
	s.closed = st.close(s.owner, s.token).reason == .None
}

@(test)
a_checked_cancel_never_creates_the_lock :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [posix.PATH_MAX + 1]u8
	f, ok := pin_fixture(t, &buf, "/rh-cancel-nolock-XXXXXX", true)
	if !ok {return}
	held := pe_names()
	defer pe_names_release(&held)
	names, named := pin_lock_names(&held, f.root)
	if !testing.expect(t, named) {return}
	lock := names.lock
	if !testing.expect_value(t, posix.rename(lock, names.aside), 0) {return}

	// A foreign pin and the selected one: neither may leave anything behind,
	// neither a lock, a marker, a recovery record nor a receipt.
	pins := [3]Plan_Pin{other_pins(f)[0], other_pins(f)[1], {f.revision, f.instance}}
	before, snapped := pe_tree(f.root)
	if !testing.expect(t, snapped) {return}
	for pin in pins {
		testing.expect(t, pe_lookup(posix.AT_FDCWD, lock) == .Absent, "the lock exists before the cancel")
		testing.expect_value(t, pin_cancel(f, pin, pin_quiet()), Pinned_Cancel.Failed)
		testing.expect(t, pe_lookup(posix.AT_FDCWD, lock) == .Absent, "the cancel created the lock")
		pe_expect_tree(t, before, f.root)
	}
}

@(test)
a_checked_cancel_retry_never_creates_the_lock :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [posix.PATH_MAX + 1]u8
	f, ok := pin_fixture(t, &buf, "/rh-cancel-retry-XXXXXX", true)
	if !ok {return}
	held := pe_names()
	defer pe_names_release(&held)
	names, named := pin_lock_names(&held, f.root)
	if !testing.expect(t, named) {return}
	lock := names.lock
	root_fd, device, inode, reason := walk_root(f.root)
	if !testing.expect_value(t, reason, st.Reason.None) {return}
	defer close_fd(root_fd)
	owner: st.Owner
	token, status := st.acquire(&owner, root_fd, device, inode)
	if !testing.expect_value(t, status.reason, st.Reason.None) {return}
	swap := Pin_Swap{owner = &owner, token = token, count = 1}
	swap.moves[0] = {lock, names.aside}
	defer if !swap.done {_ = st.close(&owner, token)}

	journal_before, snapped := pe_tree(names.journal)
	if !testing.expect(t, snapped) {return}
	got := pin_cancel(f, {f.revision, f.instance}, pin_quiet(&swap, swap_on_wait))
	if !testing.expect(t, swap.done && swap.moved && swap.closed, "the handoff was not reached") {return}
	testing.expect_value(t, got, Pinned_Cancel.Failed)
	testing.expect(t, pe_lookup(posix.AT_FDCWD, lock) == .Absent, "the retry created the lock")
	pe_expect_tree(t, journal_before, names.journal)
}

@(test)
a_run_swapped_in_during_the_handoff_is_untouched :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf, other_buf: [posix.PATH_MAX + 1]u8
	f, ok := pin_fixture(t, &buf, "/rh-swap-XXXXXX", true)
	if !ok {return}
	replacement, made := pin_fixture(t, &other_buf, "/rh-swapped-XXXXXX", true, other_snapshot)
	if !made {return}
	if !testing.expect(t, replacement.revision != f.revision) {return}
	held := pe_names()
	defer pe_names_release(&held)
	names, named := pin_move_names(&held, f.root, replacement.root)
	if !testing.expect(t, named) {return}
	here, there := names.here, names.there
	journal, other_journal := names.journal, names.other_journal

	root_fd, device, inode, reason := walk_root(f.root)
	if !testing.expect_value(t, reason, st.Reason.None) {return}
	defer close_fd(root_fd)
	owner: st.Owner
	token, status := st.acquire(&owner, root_fd, device, inode)
	if !testing.expect_value(t, status.reason, st.Reason.None) {return}
	// Host and journal move together, so the replacement is coherent and only
	// the pins can refuse it.
	swap := Pin_Swap{owner = &owner, token = token, count = 4, moves = names.moves}
	// Closing twice is harmless: the second close finds a spent token.
	defer if !swap.done {_ = st.close(&owner, token)}

	host_before, host_snapped := pe_tree(there)
	journal_before, journal_snapped := pe_tree(other_journal)
	if !testing.expect(t, host_snapped && journal_snapped) {return}
	got := pin_cancel(f, {f.revision, f.instance}, pin_quiet(&swap, swap_on_wait))
	if !testing.expect(t, swap.done && swap.moved && swap.closed, "the handoff was not reached") {return}
	testing.expect_value(t, got, Pinned_Cancel.Failed)
	// The marker of the matching busy request stays with the original host.
	testing.expect(t, pe_lookup(posix.AT_FDCWD, names.marker) == .Present, "the original host was not marked")
	// The swapped-in run sits at the original names now and is unchanged there.
	host_now, host_read := pe_tree(here)
	journal_now, journal_read := pe_tree(journal)
	if !testing.expect(t, host_read && journal_read) {return}
	testing.expect_value(t, pe_compare_rebased(host_before, host_now, here, there, context.temp_allocator), Pe_Compare.Same)
	testing.expect_value(t, pe_compare_rebased(journal_before, journal_now, journal, other_journal, context.temp_allocator), Pe_Compare.Same)
}

@(private = "file")
Head_Change :: struct {
	path:          cstring, // lifetime: the test's Pe_Names, past the last walk
	calls:         int,
	changed:       bool,
}

// Grows the journal while the confirmed walk is still validating it.
@(private = "file")
grow_head :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	h := (^Head_Change)(ctx)
	h.calls += 1
	if h.changed {return}
	fd := posix.open(h.path, {.WRONLY, .APPEND})
	if fd < 0 {return}
	defer posix.close(fd)
	byte := [1]u8{0}
	h.changed = posix.write(fd, raw_data(byte[:]), 1) == 1
}

@(test)
terminal_facts_come_from_one_confirmed_walk :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [posix.PATH_MAX + 1]u8
	f, ok := pin_fixture(t, &buf, "/rh-terminal-XXXXXX", false)
	if !ok {return}
	held := pe_names()
	defer pe_names_release(&held)
	names, named := pin_head_names(&held, f.root)
	if !testing.expect(t, named) {return}
	receipt, reason := session_read(f.root, PIN_RUN)
	if !testing.expect_value(t, reason, st.Reason.None) {return}

	session_stream_walks = 0
	got := pinned_terminal(f.root, PIN_RUN, f.revision, f.instance)
	testing.expect_value(t, session_stream_walks, 1)
	testing.expect_value(t, got, Pinned_Terminal{.Completed, .Succeeded, receipt.revision, receipt.chain})

	for pin in other_pins(f) {
		testing.expect_value(t, pinned_terminal(f.root, PIN_RUN, pin.revision, pin.instance), Pinned_Terminal{end = .Unconfirmed})
	}

	// The head moves during validation: nothing read before it is confirmed.
	change := Head_Change{path = names.head}
	changed := pinned_confirm(f.root, PIN_RUN, {f.revision, f.instance}, grow_head, &change)
	testing.expect(t, change.changed && change.calls > 0, "the walk was not reached")
	testing.expect_value(t, changed, Pinned_Terminal{end = .Unconfirmed})

	// No journal, no walk and no facts.
	if !testing.expect_value(t, posix.rename(names.journal, names.aside), 0) {return}
	session_stream_walks = 0
	testing.expect_value(t, pinned_terminal(f.root, PIN_RUN, f.revision, f.instance), Pinned_Terminal{end = .Unstarted})
	testing.expect_value(t, session_stream_walks, 0)
}

@(test)
terminal_facts_of_an_interrupted_run_appear_when_it_settles :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [posix.PATH_MAX + 1]u8
	f, ok := pin_fixture(t, &buf, "/rh-terminal-cut-XXXXXX", true)
	if !ok {return}
	testing.expect_value(t, pinned_terminal(f.root, PIN_RUN, f.revision, f.instance), Pinned_Terminal{end = .Unconfirmed})
	testing.expect_value(t, pin_cancel(f, {f.revision, f.instance}, pin_quiet()), Pinned_Cancel.Settled)
	got := pinned_terminal(f.root, PIN_RUN, f.revision, f.instance)
	testing.expect(t, got.end == .Cancelled && got.cause == .Cancelled && got.revision > 0 && got.chain != {})
}

@(test)
a_cancel_fixture_has_every_name_or_none :: proc(t: ^testing.T) {
	pe_expect_all_or_nothing(t, proc(n: ^Pe_Names) -> (cstring, bool) {return pin_receipt_name(n, "/r")})
	pe_expect_all_or_nothing(t, proc(n: ^Pe_Names) -> (Pin_Lock, bool) {return pin_lock_names(n, "/r")})
	pe_expect_all_or_nothing(t, proc(n: ^Pe_Names) -> (Pin_Moves, bool) {return pin_move_names(n, "/r", "/o")})
	pe_expect_all_or_nothing(t, proc(n: ^Pe_Names) -> (Pin_Head, bool) {return pin_head_names(n, "/r")})
}

// Presence needs a successful lookup and absence needs ENOENT.
@(test)
a_hard_lookup_error_is_neither_present_nor_absent :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &buf, "/rh-lookup-XXXXXX")
	defer posix.rmdir(cstring(&buf[0]))
	held := pe_names()
	defer pe_names_release(&held)
	file := pe_cname(&held, pe_name(&held, root, "/file"))
	below := pe_cname(&held, pe_name(&held, root, "/file/cancel"))
	if !testing.expect(t, held.ok) {return}
	testing.expect_value(t, pe_lookup(posix.AT_FDCWD, file), Pe_Lookup.Absent)
	fd := posix.open(file, {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600))
	if !testing.expect(t, fd >= 0) {return}
	posix.close(fd)
	defer posix.unlink(file)
	testing.expect_value(t, pe_lookup(posix.AT_FDCWD, file), Pe_Lookup.Present)
	// ENOTDIR: a file stands where a directory is named.
	testing.expect_value(t, pe_lookup(posix.AT_FDCWD, below), Pe_Lookup.Unknown)
}

@(test)
every_terminal_cause_has_one_pinned_end :: proc(t: ^testing.T) {
	for cause in rs.Cause {
		want: Pinned_End
		switch cause {
		case .None: want = .Unconfirmed
		case .Succeeded: want = .Completed
		case .Cancelled: want = .Cancelled
		case .Failed, .Step_Limit, .Timeout, .Stalled, .Ambiguous, .Exhausted, .Internal, .Out_Of_Memory: want = .Failed
		}
		testing.expect_value(t, pinned_end(cause), want)
	}
}
